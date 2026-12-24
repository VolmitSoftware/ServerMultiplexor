import 'dart:convert';
import 'dart:io';

import 'project_admission.dart';
import 'project_build_limits.dart';

import 'package:path/path.dart' as p;

import 'project_files.dart';
import 'project_host.dart';
import 'project_java_homes.dart';
import 'project_model.dart';
import 'project_process.dart';
import 'project_source.dart';
import 'project_workspace.dart' show projectFreeBytes;
import '../../utils/async_work_pool.dart';
import '../../utils/delete_path.dart';

const Set<String> projectActiveStates = <String>{
  'queued',
  'preparing',
  'running',
};
const int projectRetainedRuns = 30;
const Set<String> _runLogs = <String>{'declarations', 'logs', 'worker.log'};
const List<String> _legacyCaches = <String>['gradle-home', 'task-cache'];
const String _artifactRecord = '.retained.json';

class ProjectStore {
  static final Map<String, AsyncGate> _gates = <String, AsyncGate>{};
  ProjectStore(String workspace)
    : workspace = p.normalize(p.absolute(workspace)),
      directory = Directory(
        p.join(workspace, '.manager-state', 'project-builds'),
      ),
      workDirectory = Directory(projectWorkRoot(workspace));

  final String workspace;
  final Directory directory;
  final Directory workDirectory;
  int _discards = 0;
  // Parsed state keyed by file stamp, so polling readers such as the
  // dashboard re-parse only files that changed.
  (String, List<BuildProject>)? _catalogCache;
  (String, Map<String, ProjectSource>)? _sourcesCache;
  final Map<String, (String, Map<String, Object?>)> _runCache =
      <String, (String, Map<String, Object?>)>{};
  List<Map<String, Object?>>? _runsCache;
  File get catalogFile => File(p.join(directory.path, 'catalog.json'));
  File get dashboardFile => File(p.join(directory.path, 'dashboard.json'));
  File get limitsFile => File(p.join(directory.path, 'limits.json'));
  File get destinationsFile =>
      File(p.join(directory.path, 'destinations.json'));
  File get sourcesFile => File(p.join(directory.path, 'sources.json'));
  File get sourceDeclarationsFile =>
      File(p.join(directory.path, 'source-declarations.json'));
  File get _health => File(p.join(directory.path, 'server-health.json'));

  // The monitor owns telemetry. The worker never opens a second connection.
  void publishServerTps(DateTime time, double? value) {
    try {
      projectAtomicJson(_health, {
        'at': time.millisecondsSinceEpoch,
        'tps': value,
      });
    } on FileSystemException {
      // The worker expires a missing or stale sample automatically.
    }
  }

  double? recentServerTps() {
    try {
      if (!_health.existsSync()) return null;
      final data = projectReadJson(_health);
      final at = data['at'];
      final value = data['tps'];
      if (at is! int || value is! num) return null;
      final age = DateTime.now().millisecondsSinceEpoch - at;
      return age >= 0 && age <= 10000 ? value.toDouble() : null;
    } on Exception {
      return null;
    }
  }

  File get workerFile => File(p.join(directory.path, 'worker.json'));
  File get warningsFile => File(p.join(directory.path, 'warnings.log'));
  Directory get quarantineDirectory =>
      Directory(p.join(directory.path, 'quarantine'));
  File runFile(String id) =>
      File(p.join(directory.path, 'runs', projectIdentifier(id), 'run.json'));
  Directory runWork(String id) =>
      Directory(p.join(workDirectory.path, 'runs', projectIdentifier(id)));

  /// Content-addressed copies of the sources a run captured.
  Directory runSnapshots(String id) =>
      Directory(p.join(runWork(id).path, 'snapshot'));
  File cancelFile(String id) => File(p.join(runFile(id).parent.path, 'cancel'));
  Directory get trashDirectory =>
      Directory(p.join(workDirectory.path, 'trash'));
  Directory get workspacesDirectory =>
      Directory(p.join(workDirectory.path, 'workspaces'));

  Directory get checkoutsDirectory =>
      Directory(p.join(workDirectory.path, 'checkouts'));

  /// Where the committed tree of a branch source is checked out.
  Directory sourceCheckout(String project, String source) => Directory(
    p.join(checkoutsDirectory.path, projectSourceFolder(project, source)),
  );

  /// Where the last successful outputs of a target built from [source], a
  /// [ProjectSource.key], are kept between runs.
  Directory artifactDirectory(
    String project,
    String target, {
    String source = '',
  }) => Directory(
    p.join(
      workDirectory.path,
      'artifacts',
      projectSourceFolder(project, source),
      projectIdentifier(target),
    ),
  );

  File sourceIndex(String source) => File(
    p.join(
      workDirectory.path,
      'source-index',
      '${projectDigest(p.normalize(source)).substring(0, 24)}.json',
    ),
  );

  /// Size and timestamps of [file], or null when it is missing.
  static String? _stamp(File file) {
    FileStat stat = file.statSync();
    return stat.type == FileSystemEntityType.notFound
        ? null
        : '${stat.modified.microsecondsSinceEpoch}:'
              '${stat.changed.microsecondsSinceEpoch}:${stat.size}';
  }

  /// The registered projects; the same list until the catalog changes.
  List<BuildProject> projects() {
    String? stamp = _stamp(catalogFile);
    if (stamp == null) return <BuildProject>[];
    if (_catalogCache case (
      String cached,
      List<BuildProject> projects,
    ) when cached == stamp) {
      return projects;
    }
    try {
      Map<String, Object?> saved = projectReadJson(catalogFile);
      List<BuildProject> projects = List<BuildProject>.unmodifiable(
        (saved['projects'] as List<Object?>).map(
          (Object? item) => BuildProject.fromJson(projectObject(item)),
        ),
      );
      _catalogCache = (stamp, projects);
      return projects;
    } on FormatException catch (error) {
      _quarantine(catalogFile, 'catalog', error);
    } on TypeError catch (error) {
      _quarantine(catalogFile, 'catalog', error);
    } on FileSystemException catch (error) {
      if (catalogFile.existsSync()) _quarantine(catalogFile, 'catalog', error);
    }
    return <BuildProject>[];
  }

  /// The saved source selection of each project that does not build its
  /// working tree; the same map until the file changes.
  Map<String, ProjectSource> sourceSelections() {
    String? stamp = _stamp(sourcesFile);
    if (stamp == null) return const <String, ProjectSource>{};
    if (_sourcesCache case (
      String cached,
      Map<String, ProjectSource> selections,
    ) when cached == stamp) {
      return selections;
    }
    try {
      Map<String, Object?> saved = projectReadJson(sourcesFile);
      Object? selections = saved['selections'];
      if (saved['schema'] != 1 || selections is! Map<String, Object?>) {
        throw const FormatException('Invalid project source selections');
      }
      Map<String, ProjectSource> parsed =
          Map<String, ProjectSource>.unmodifiable(<String, ProjectSource>{
            for (MapEntry<String, Object?> entry in selections.entries)
              projectIdentifier(entry.key): ProjectSource.fromJson(
                projectObject(entry.value),
              ),
          });
      _sourcesCache = (stamp, parsed);
      return parsed;
    } on FormatException catch (error) {
      _quarantine(sourcesFile, 'sources', error);
    } on FileSystemException catch (error) {
      if (sourcesFile.existsSync()) _quarantine(sourcesFile, 'sources', error);
    }
    return const <String, ProjectSource>{};
  }

  /// The [ProjectSource.key] of [project]'s saved selection.
  String selectedSourceKey(String project) =>
      sourceSelections()[project]?.key ?? '';

  /// Every run record, newest first. Unchanged records are the same maps as
  /// the last call, and the list itself is the same while nothing changed.
  List<Map<String, Object?>> runs() {
    Directory root = Directory(p.join(directory.path, 'runs'));
    if (!root.existsSync()) {
      _runCache.clear();
      return _runsCache = const <Map<String, Object?>>[];
    }
    List<Map<String, Object?>> result = <Map<String, Object?>>[];
    Set<String> present = <String>{};
    for (Directory entry in root.listSync().whereType<Directory>()) {
      File file = File(p.join(entry.path, 'run.json'));
      String? stamp = _stamp(file);
      if (stamp == null) continue;
      present.add(file.path);
      if (_runCache[file.path] case (
        String cached,
        Map<String, Object?> run,
      ) when cached == stamp) {
        result.add(run);
        continue;
      }
      try {
        Map<String, Object?> run = projectReadJson(file);
        if (run['id'] is! String ||
            run['status'] is! String ||
            run['createdAt'] is! String) {
          throw const FormatException('Run record lacks id, status or time');
        }
        _runCache[file.path] = (stamp, run);
        result.add(run);
      } on FormatException catch (error) {
        _quarantine(entry, 'run-${p.basename(entry.path)}', error);
      } on FileSystemException catch (error) {
        if (file.existsSync()) {
          _quarantine(entry, 'run-${p.basename(entry.path)}', error);
        }
      }
    }
    _runCache.removeWhere((String path, _) => !present.contains(path));
    result.sort(
      (Map<String, Object?> a, Map<String, Object?> b) =>
          (b['createdAt'] as String).compareTo(a['createdAt'] as String),
    );
    List<Map<String, Object?>>? previous = _runsCache;
    if (previous != null &&
        previous.length == result.length &&
        Iterable<int>.generate(
          result.length,
        ).every((int index) => identical(previous[index], result[index]))) {
      return previous;
    }
    return _runsCache = List<Map<String, Object?>>.unmodifiable(result);
  }

  /// The Projects dashboard's remembered checks, cursor, tree and build
  /// switches; empty when none were saved or the file is damaged.
  Map<String, Object?> dashboardState() {
    try {
      return projectReadJson(dashboardFile);
    } on FormatException {
      return <String, Object?>{};
    } on FileSystemException {
      return <String, Object?>{};
    }
  }

  void saveDashboardState(Map<String, Object?> state) =>
      projectAtomicJson(dashboardFile, state);

  void _quarantine(FileSystemEntity entry, String name, Object error) {
    quarantineDirectory.createSync(recursive: true);
    String destination = p.join(quarantineDirectory.path, name);
    if (FileSystemEntity.typeSync(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      destination = '$destination-${DateTime.now().microsecondsSinceEpoch}';
    }
    try {
      entry.renameSync(destination);
    } on FileSystemException {
      return;
    }
    warningsFile.writeAsStringSync(
      '${DateTime.now().toUtc().toIso8601String()} Moved unreadable ${entry.path} to $destination: ${'$error'.split('\n').first}\n',
      mode: FileMode.append,
    );
  }

  /// The record of a target's retained artifacts from [source], or null
  /// before its first successful build from there.
  Map<String, Object?>? retainedRecord(
    String project,
    String target, {
    String source = '',
  }) {
    File record = File(
      p.join(
        artifactDirectory(project, target, source: source).path,
        _artifactRecord,
      ),
    );
    if (!record.existsSync()) return null;
    try {
      Map<String, Object?> saved = projectReadJson(record);
      return saved['schema'] == 1 && saved['artifacts'] is List<Object?>
          ? saved
          : null;
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  /// The sources a target has retained artifacts from, as
  /// [ProjectSource.key]s.
  List<String> retainedSources(String project, String target) {
    Directory root = Directory(p.join(workDirectory.path, 'artifacts'));
    if (!root.existsSync()) return <String>[];
    return <String>[
      for (Directory folder in root.listSync().whereType<Directory>())
        if (projectSourceFolderParts(p.basename(folder.path)) case (
          String owner,
          String source,
        ) when owner == project)
          if (File(p.join(folder.path, target, _artifactRecord)).existsSync())
            source,
    ]..sort();
  }

  /// Catalog targets with kept build outputs from their project's selected
  /// source, as `project:target`. Checks only that the record exists, so the
  /// dashboard can poll it.
  Set<String> retainedTargets() => <String>{
    for (BuildProject project in projects())
      for (ProjectTarget target in project.targets)
        if (File(
          p.join(
            artifactDirectory(
              project.id,
              target.id,
              source: selectedSourceKey(project.id),
            ).path,
            _artifactRecord,
          ),
        ).existsSync())
          '${project.id}:${target.id}',
  };

  /// The output files kept from the last successful build of a target from
  /// [source].
  List<File> retainedArtifacts(
    String project,
    String target, {
    String source = '',
  }) => <File>[
    for (Object? item
        in retainedRecord(project, target, source: source)?['artifacts']
                as List<Object?>? ??
            const <Object?>[])
      if (item is Map<String, Object?> && item['file'] is String)
        if (File(item['file'] as String) case File file when file.existsSync())
          file,
  ];

  /// Replaces the retained outputs of a target built from [source] with
  /// [artifacts], each naming its built file as `source`. Returns the records
  /// pointing at the copies, each carrying the source as `buildSource`. A
  /// file that no longer matches its given `sha256` leaves the old ones.
  Future<List<Map<String, Object?>>> retainArtifacts(
    String project,
    String target, {
    required String runId,
    required String fingerprint,
    required List<Map<String, Object?>> artifacts,
    ProjectSource source = const ProjectSource.workingTree(),
    bool untested = false,
  }) async {
    Directory retained = artifactDirectory(project, target, source: source.key);
    Directory staging = Directory(
      '${retained.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
    )..createSync(recursive: true);
    try {
      List<Map<String, Object?>> records = <Map<String, Object?>>[];
      for (Map<String, Object?> artifact in artifacts) {
        File output = File(artifact['source'] as String);
        String name = p.basename(output.path);
        File staged = File(p.join(staging.path, name));
        if (name == _artifactRecord || staged.existsSync()) {
          throw StateError('Artifact filename collision: $name');
        }
        await output.copy(staged.path);
        String hash = await projectFileHash(staged);
        if ((artifact['sha256'] ?? hash) != hash) {
          throw FileSystemException('Artifact changed', output.path);
        }
        records.add(<String, Object?>{
          for (MapEntry<String, Object?> entry in artifact.entries)
            if (entry.key != 'source') entry.key: entry.value,
          'file': p.join(retained.path, name),
          'sha256': hash,
          'size': staged.lengthSync(),
          'buildSource': source.toJson(),
          if (untested) 'untested': true,
        });
      }
      projectAtomicJson(
        File(p.join(staging.path, _artifactRecord)),
        <String, Object?>{
          'schema': 1,
          'project': project,
          'target': target,
          'runId': runId,
          'fingerprint': fingerprint,
          'source': source.toJson(),
          if (untested) 'untested': true,
          'retainedAt': DateTime.now().toUtc().toIso8601String(),
          'artifacts': records,
        },
      );
      discard(retained);
      staging.renameSync(retained.path);
      return records;
    } finally {
      if (staging.existsSync()) staging.deleteSync(recursive: true);
    }
  }

  /// True while a worker is alive, even between runs of its queue.
  bool workerAlive() {
    try {
      Object? beat = projectReadJson(workerFile)['heartbeatAt'];
      return beat is String &&
          DateTime.now().difference(DateTime.parse(beat)) <=
              const Duration(seconds: 45);
    } on FormatException {
      return false;
    } on FileSystemException {
      return false;
    }
  }

  /// Removes downloads and scratch from older Multiplexor versions and
  /// unfinished scans. Workspaces and retained artifacts stay.
  void clearCache() {
    discardLegacyCaches();
    _discardDiscoveries();
    pruneRuns();
  }

  void discardLegacyCaches() {
    for (String name in _legacyCaches) {
      discard(Directory(p.join(workDirectory.path, name)));
    }
  }

  void _discardDiscoveries() {
    if (!workDirectory.existsSync()) return;
    for (FileSystemEntity entry in workDirectory.listSync(followLinks: false)) {
      if (p.basename(entry.path).startsWith('discovery-')) discard(entry);
    }
  }

  /// Keeps the newest [projectRetainedRuns] runs plus active ones; finished
  /// runs keep only their logs.
  void pruneRuns() {
    List<Map<String, Object?>> history = runs();
    Set<String> kept = <String>{};
    for (int index = 0; index < history.length; index++) {
      Map<String, Object?> run = history[index];
      String id = run['id'] as String;
      bool active = projectActiveStates.contains(run['status']);
      if (index >= projectRetainedRuns && !active) {
        discard(runWork(id));
        runFile(id).parent.deleteSync(recursive: true);
        continue;
      }
      kept.add(id);
      if (!active) _discardLeftovers(runWork(id));
    }
    Directory work = Directory(p.join(workDirectory.path, 'runs'));
    if (!work.existsSync()) return;
    for (FileSystemEntity entry in work.listSync(followLinks: false)) {
      String id = p.basename(entry.path);
      if (!kept.contains(id) && !runFile(id).existsSync()) discard(entry);
    }
  }

  Future<void> emptyTrash() async {
    if (FileSystemEntity.typeSync(trashDirectory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    for (FileSystemEntity entry in trashDirectory.listSync(
      followLinks: false,
    )) {
      await deletePath(entry.path);
    }
  }

  void _discardLeftovers(Directory work) {
    if (!work.existsSync()) return;
    for (FileSystemEntity entry in work.listSync(followLinks: false)) {
      String name = p.basename(entry.path);
      if (name == 'declarations' && entry is Directory) {
        for (FileSystemEntity item in entry.listSync(followLinks: false)) {
          if (!item.path.endsWith('.log')) discard(item);
        }
      } else if (!_runLogs.contains(name)) {
        discard(entry);
      }
    }
  }

  /// Moves [entry] into the trash; [emptyTrash] deletes it later.
  void discard(FileSystemEntity entry) {
    if (FileSystemEntity.typeSync(entry.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return;
    }
    trashDirectory.createSync(recursive: true);
    if (FileSystemEntity.typeSync(trashDirectory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException(
        'Invalid project build trash',
        trashDirectory.path,
      );
    }
    try {
      entry.renameSync(
        p.join(
          trashDirectory.path,
          '$pid-${DateTime.now().microsecondsSinceEpoch}-${_discards++}',
        ),
      );
    } on FileSystemException {
      if (FileSystemEntity.typeSync(entry.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        rethrow;
      }
    }
  }

  Future<T> locked<T>(Future<T> Function() action) =>
      _gates.putIfAbsent(workspace, AsyncGate.new).run(() => _locked(action));

  Future<T> _locked<T>(Future<T> Function() action) async {
    directory.createSync(recursive: true);
    RandomAccessFile lock = File(
      p.join(directory.path, 'operation.lock'),
    ).openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.exclusive);
      return await action();
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == 35 || error.osError?.errorCode == 11) {
        throw const FileSystemException(
          'Another project operation owns the workspace',
        );
      }
      rethrow;
    } finally {
      lock.closeSync();
    }
  }

  File get queueSignal => File(p.join(directory.path, 'queue.signal'));
  void signalQueue() {
    queueSignal.writeAsStringSync('${DateTime.now().microsecondsSinceEpoch}');
  }

  /// Called only by the holder of worker.lock. Any preparing or running
  /// record must belong to a coordinator that exited without settling it.
  Future<void> recoverAbandonedRuns({String? cancelId}) async {
    for (Map<String, Object?> stored in runs()) {
      if (!projectActiveStates.contains(stored['status'])) continue;
      String previousId = stored['id'] as String;
      if (stored['status'] == 'queued' && previousId != cancelId) continue;
      // A declaration can have launched before a target log was registered.
      final declarations = Directory(
        p.join(runWork(previousId).path, 'declarations'),
      );
      if (declarations.existsSync()) {
        for (final record in declarations.listSync().whereType<File>()) {
          if (record.path.endsWith('.log.process.json')) {
            await stopRecordedProjectProcess(
              File(
                record.path.substring(
                  0,
                  record.path.length - '.process.json'.length,
                ),
              ),
            );
          }
        }
      }
      if (!runFile(previousId).existsSync()) continue;
      // A fresh copy: the store's cached records must not change in place.
      Map<String, Object?> previous = projectReadJson(runFile(previousId));
      for (Map<String, Object?> job in (previous['jobs'] as List<Object?>).map(
        projectObject,
      )) {
        String? log = job['logPath'] as String?;
        if (log != null) await stopRecordedProjectProcess(File(log));
        if (projectActiveStates.contains(job['status'])) {
          job['status'] = previousId == cancelId ? 'cancelled' : 'interrupted';
        }
        // The jar was built; only its delivery stopped with the worker.
        if (job['deliveryStatus'] == 'running') {
          job['deliveryStatus'] = 'failed';
          job['deliveryWarning'] =
              'Delivery was interrupted when the build worker stopped';
          job['currentTask'] = 'Delivery failed';
        }
      }
      previous['status'] = previousId == cancelId ? 'cancelled' : 'interrupted';
      previous['finishedAt'] = DateTime.now().toUtc().toIso8601String();
      previous['error'] = 'Build worker heartbeat expired';
      // `projects kill` can delete the record while its processes stop.
      if (!runFile(previousId).existsSync()) continue;
      projectAtomicJson(runFile(previousId), previous);
    }
  }

  /// Discovery uses writable shared inputs. Take coordinator ownership first
  /// so an active build can finish catalog updates before a scan takes the
  /// operation lock.
  Future<T> withDiscoveryOwnership<T>(Future<T> Function() scan) async {
    directory.createSync(recursive: true);
    final lock = File(
      p.join(directory.path, 'worker.lock'),
    ).openSync(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
      return await locked(scan);
    } finally {
      lock.closeSync();
    }
  }

  /// Registers every project under [path]. Projects whose build files match
  /// the catalog keep their entry. The rest share available host capacity.
  Future<List<BuildProject>> scan(
    String path,
    void Function(String) report, {
    int concurrency = 1,
    Future<ProjectHostSample> Function(Set<int>)? probe,
  }) async {
    Directory requested = Directory(path);
    if (!requested.existsSync()) {
      throw FileSystemException('Source directory does not exist', path);
    }
    String root = requested.resolveSymbolicLinksSync();
    if (File(p.join(root, 'gradle', 'multiplexor.gradle')).existsSync()) {
      root = p.dirname(root);
    }
    List<String> candidates = <String>[];
    void discover(Directory dir, int depth) {
      if (File(p.join(dir.path, 'gradle', 'multiplexor.gradle')).existsSync() &&
          File(p.join(dir.path, 'gradlew')).existsSync()) {
        candidates.add(p.split(p.relative(dir.path, from: root)).join('/'));
        return;
      }
      if (depth == 0) return;
      for (FileSystemEntity entry in dir.listSync(followLinks: false)) {
        if (entry is Directory && projectSourceEntry(p.basename(entry.path))) {
          discover(entry, depth - 1);
        }
      }
    }

    discover(Directory(root), 3);
    candidates.sort();
    if (candidates.isEmpty) {
      throw const FormatException(
        'No Gradle projects declare gradle/multiplexor.gradle',
      );
    }
    List<BuildProject> saved = projects();
    Map<String, BuildProject> known = <String, BuildProject>{
      for (BuildProject project in saved)
        if (project.sourceRoot == root) project.relativePath: project,
    };
    Map<String, ProjectSourceTree> trees = <String, ProjectSourceTree>{};
    for (String candidate in candidates) {
      report('Capturing $candidate');
      String source = p.join(root, candidate);
      trees[candidate] = await indexProjectSources(
        source,
        boundary: root,
        cache: sourceIndex(source),
      );
    }
    List<String> changed = candidates
        .where(
          (String candidate) =>
              known[candidate]?.definitionHash !=
              trees[candidate]!.definitionHash,
        )
        .toList();
    for (String candidate in candidates) {
      if (!changed.contains(candidate)) report('Unchanged $candidate');
    }
    _discardDiscoveries();
    Map<String, BuildProject> declared = <String, BuildProject>{};
    if (changed.isNotEmpty) {
      workDirectory.createSync(recursive: true);
      Directory scan = workDirectory.createTempSync('discovery-');
      try {
        File init = File(p.join(scan.path, 'metadata.init.gradle'))
          ..writeAsStringSync(projectMetadataInit);
        String sourceRoot = p.join(scan.path, 'sources');
        for (String candidate in candidates) {
          await syncProjectTree(
            trees[candidate]!,
            p.join(sourceRoot, candidate),
          );
        }
        Map<String, String> copiedHashes = <String, String>{
          for (String source in candidates)
            Directory(p.join(sourceRoot, source)).resolveSymbolicLinksSync():
                trees[source]!.hash,
        };
        Map<String, String> javaEnvironment =
            (await ProjectJavaHomes.discover()).gradleEnvironment;
        final policy = limitsFile.existsSync()
            ? ProjectBuildLimits.fromJson(projectReadJson(limitsFile))
            : ProjectBuildLimits.defaults();
        if (policy.mode == ProjectMode.hold) {
          throw const FormatException(
            'Builds are on hold. Resume before scanning projects.',
          );
        }
        final admission = ProjectAdmission(
          () => policy,
          probe: probe,
          serverTps: recentServerTps,
          freeDiskBytes: () => projectFreeBytes(workDirectory.path),
        );
        List<BuildProject> read = await boundedMap(changed, (String candidate) {
          report('Reading $candidate targets');
          return admission.run(
            run: 'scan',
            key: 'metadata:$candidate',
            ceiling: policy,
            cores: 1,
            memoryMiB: projectWorkerMemoryMiB,
            build: (allocation) => readProjectDeclaration(
              allocation: allocation,
              sources: sourceRoot,
              relativePath: candidate,
              sourceRoot: root,
              init: init,
              log: File(
                p.join(
                  scan.path,
                  '${projectDigest(candidate).substring(0, 12)}.log',
                ),
              ),
              sourceHashes: copiedHashes,
              javaEnvironment: javaEnvironment,
            ),
          );
        }, concurrency: concurrency);
        for (int index = 0; index < changed.length; index++) {
          declared[changed[index]] = read[index];
        }
        await scan.delete(recursive: true);
      } catch (_) {
        report('Discovery files retained at ${scan.path}');
        rethrow;
      }
    }
    List<BuildProject> discovered = <BuildProject>[
      for (String candidate in candidates)
        declared[candidate] ?? known[candidate]!,
    ];
    List<BuildProject> combined = <BuildProject>[
      ...saved.where((BuildProject item) => item.sourceRoot != root),
      ...discovered,
    ];
    Map<String, BuildProject> byId = <String, BuildProject>{};
    for (BuildProject project in combined) {
      if (byId.containsKey(project.id)) {
        throw FormatException('Duplicate project: ${project.id}');
      }
      byId[project.id] = project;
    }
    ProjectPlan plan = ProjectPlan(byId, <String>[
      for (BuildProject project in combined)
        for (ProjectTarget target in project.targets)
          '${project.id}:${target.id}',
    ]);
    for (BuildProject project in discovered) {
      for (ProjectSourceInput input in plan.inputsFor(project.id)) {
        String resolved = File(input.key).resolveSymbolicLinksSync();
        String boundary = Directory(
          input.sourceRoot,
        ).resolveSymbolicLinksSync();
        if (!p.isWithin(boundary, resolved)) {
          throw FileSystemException(
            'Source input leaves the registered source root',
            input.key,
          );
        }
      }
    }
    projectAtomicJson(catalogFile, <String, Object?>{
      'schema': 1,
      'scannedAt': DateTime.now().toUtc().toIso8601String(),
      'projects': combined
          .map((BuildProject project) => project.toJson())
          .toList(),
    });
    return discovered;
  }

  Future<void> registerDeclarations(
    Map<String, String> previousHashes,
    List<BuildProject> declared,
  ) => locked(() async {
    if (!catalogFile.existsSync()) return;
    Map<String, BuildProject> byId = <String, BuildProject>{
      for (BuildProject project in declared) project.id: project,
    };
    projectAtomicJson(catalogFile, <String, Object?>{
      ...projectReadJson(catalogFile),
      'projects': <Object?>[
        for (BuildProject saved in projects())
          if (byId[saved.id] case BuildProject current
              when saved.definitionHash == previousHashes[saved.id] &&
                  saved.directory == current.directory)
            current.withSource(null).toJson()
          else
            saved.toJson(),
      ],
    });
  });
}

Future<BuildProject> readProjectDeclaration({
  required String sources,
  required String relativePath,
  required String sourceRoot,
  required File init,
  required ProjectAllocation allocation,
  required File log,
  required Map<String, String> sourceHashes,
  required Map<String, String> javaEnvironment,
  bool Function()? cancelled,
}) async {
  String directory = p.join(sources, relativePath);
  String definitionHash = await projectDefinitionHash(Directory(directory));
  ProjectProcessResult result = await runProjectProcess(
    executable: p.join(
      directory,
      Platform.isWindows ? 'gradlew.bat' : 'gradlew',
    ),
    arguments: <String>[
      '--no-daemon',
      '--console=plain',
      ...allocation.gradleArguments(projectJvm: projectJvmArguments(directory)),
      '--init-script',
      init.path,
      '-q',
      'multiplexorMetadata',
      ...localSourceArguments(sources),
    ],
    directory: directory,
    log: log,
    cancelled: cancelled,
    environment: <String, String>{
      ...javaEnvironment,
      ...allocation.environment,
      'MULTIPLEXOR_SOURCE_HASHES': jsonEncode(sourceHashes),
    },
    onStart: (pid) => allocation.pid = pid,
    timeout: const Duration(minutes: 15),
  );
  String? line = result.lines
      .where((String line) => line.startsWith('MULTIPLEXOR_PROJECT='))
      .lastOrNull;
  if (result.exitCode != 0 || line == null) {
    throw StateError(
      'Cannot read $relativePath targets (${result.exitCode}). ${projectGradleFailure(result.lines) ?? result.lines.take(20).join('\n')}\nLogs: ${log.path}',
    );
  }
  Map<String, Object?> metadata = projectObject(
    jsonDecode(line.substring('MULTIPLEXOR_PROJECT='.length)),
  );
  metadata['sourceRoot'] = sourceRoot;
  metadata['relativePath'] = relativePath;
  metadata['definitionHash'] = definitionHash;
  return BuildProject.fromJson(metadata);
}

List<String> localSourceArguments(String sources) => <String>[
  for (MapEntry<String, String> entry in <String, String>{
    'VolmLib': 'VolmLib',
    'Iris': 'Iris',
    'HiddenOre': 'HiddenOre',
  }.entries)
    if (Directory(p.join(sources, entry.key)).existsSync()) ...<String>[
      '-PuseLocal${entry.value}=true',
      '-Plocal${entry.value}Directory=${p.join(sources, entry.key)}',
    ],
];
