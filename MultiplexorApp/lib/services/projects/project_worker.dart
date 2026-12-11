import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'project_build_limits.dart';
import 'project_deployment.dart';
import 'project_files.dart';
import 'project_java_homes.dart';
import 'project_model.dart';
import 'project_process.dart';
import 'project_remote.dart';
import 'project_schedule.dart';
import 'project_source.dart';
import 'project_store.dart';
import 'project_workspace.dart';

class ProjectWorker {
  ProjectWorker(this.store, this.run, {ProjectRemote? remote})
    : _remote = remote;

  final ProjectStore store;
  final Map<String, Object?> run;
  final ProjectRemote? _remote;
  final Map<String, Future<void>> _running = <String, Future<void>>{};
  final Map<String, ProjectSourceTree> _trees = <String, ProjectSourceTree>{};
  final Map<String, ProjectSourceTree> _inputTrees =
      <String, ProjectSourceTree>{};
  final Map<String, ProjectSourceOrigin> _origins =
      <String, ProjectSourceOrigin>{};
  final Map<String, String> _inputHashes = <String, String>{};
  final Map<String, String> _sourceHashes = <String, String>{};
  final Map<String, String> _toolchain = <String, String>{};
  final Map<String, Object> _declarationFailures = <String, Object>{};
  late final ProjectJavaHomes _javaHomes;
  late ProjectPlan plan;
  late final List<Map<String, Object?>> jobs;
  late final Directory work;
  late final File budgetInit;
  String get id => run['id'] as String;
  bool get cancelled => store.cancelFile(id).existsSync();

  /// Builds [run], then every run queued behind it. When another worker owns
  /// the queue, that worker builds [run] instead.
  Future<int> execute() async {
    int result = 1;
    Set<String> processed = <String>{};
    while (true) {
      RandomAccessFile? lock = await _lockQueue();
      if (lock == null) return result;
      Timer beat = Timer.periodic(const Duration(seconds: 2), (_) => _beat());
      try {
        _beat();
        await _guard('Emptying the build trash', store.emptyTrash);
        if (processed.add(id)) result = await _process();
        for (
          Map<String, Object?>? next = _nextQueued(processed);
          next != null;
          next = _nextQueued(processed)
        ) {
          processed.add(next['id'] as String);
          await _guard(
            'Queued run ${next['id']}',
            () => ProjectWorker(store, next!, remote: _remote)._process(),
          );
        }
        await _guard('Pruning old runs', () {
          store.discardLegacyCaches();
          store.pruneRuns();
        });
        await _guard('Emptying the build trash', store.emptyTrash);
      } finally {
        beat.cancel();
        if (store.workerFile.existsSync()) store.workerFile.deleteSync();
        lock.closeSync();
      }
      // A build queued while the lock was being released has no other worker.
      if (_nextQueued(processed) == null) return result;
    }
  }

  Future<RandomAccessFile?> _lockQueue() async {
    store.directory.createSync(recursive: true);
    RandomAccessFile lock = File(
      p.join(store.directory.path, 'worker.lock'),
    ).openSync(mode: FileMode.append);
    DateTime deadline = DateTime.now().add(const Duration(seconds: 5));
    while (true) {
      try {
        lock.lockSync(FileLock.exclusive);
        return lock;
      } on FileSystemException {
        if (DateTime.now().isAfter(deadline)) {
          lock.closeSync();
          return null;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  void _beat() {
    projectAtomicJson(store.workerFile, <String, Object?>{
      'pid': pid,
      'heartbeatAt': DateTime.now().toUtc().toIso8601String(),
    });
  }

  Map<String, Object?>? _nextQueued(Set<String> processed) => store
      .runs()
      .reversed
      .where(
        (Map<String, Object?> item) =>
            item['status'] == 'queued' && !processed.contains(item['id']),
      )
      .firstOrNull;

  Future<int> _process() async {
    try {
      if (store.runFile(id).existsSync() &&
          projectReadJson(store.runFile(id))['status'] != 'queued') {
        return 1;
      }
    } on FormatException {
      return 1;
    }
    work = store.runWork(id)..createSync(recursive: true);
    Timer? heartbeat;
    try {
      Map<String, BuildProject> projects = <String, BuildProject>{
        for (Object? item in run['projects'] as List<Object?>)
          BuildProject.fromJson(projectObject(item)).id: BuildProject.fromJson(
            projectObject(item),
          ),
      };
      plan = ProjectPlan(projects, projectStrings(run['targets']));
      jobs = (run['jobs'] as List<Object?>).map(projectObject).toList();
      run['jobs'] = jobs;
      run['status'] = 'preparing';
      run['startedAt'] = DateTime.now().toUtc().toIso8601String();
      run['workerPid'] = pid;
      _save();
      heartbeat = Timer.periodic(const Duration(seconds: 2), (_) => _save());
      _javaHomes = await ProjectJavaHomes.discover();
      await _capture();
      await _inspectTools();
      if (cancelled) {
        for (Map<String, Object?> job in jobs) {
          if (projectActiveStates.contains(job['status'])) {
            job['status'] = 'cancelled';
          }
        }
      } else {
        run['status'] = 'running';
        budgetInit = File(p.join(work.path, 'budget.init.gradle'))
          ..writeAsStringSync(projectBudgetInit);
        await _guard('Workspace eviction', _evict);
        await _schedule();
      }
      run['status'] = cancelled
          ? 'cancelled'
          : jobs.every(
              (Map<String, Object?> job) =>
                  job['status'] == 'succeeded' || job['status'] == 'skipped',
            )
          ? 'succeeded'
          : 'failed';
      // A jar that could not be delivered is still a good build, so delivery
      // problems warn instead of failing the run.
      List<String> undelivered = <String>[
        for (Map<String, Object?> job in jobs)
          if (job['deliveryWarning'] != null) job['key'] as String,
      ];
      if (undelivered.isNotEmpty) {
        run['warning'] =
            'Delivery failed for ${undelivered.join(', ')}; see target logs';
      }
      return run['status'] == 'succeeded' ? 0 : 1;
    } catch (error, trace) {
      run['status'] = cancelled ? 'cancelled' : 'failed';
      run['error'] = projectErrorText(error);
      _workerLog('$error\n$trace');
      for (Object? item in run['jobs'] as List<Object?>) {
        Map<String, Object?> job = projectObject(item);
        if (projectActiveStates.contains(job['status'])) {
          job['status'] = cancelled ? 'cancelled' : 'blocked';
          job['error'] = projectErrorText(error);
        }
      }
      return 1;
    } finally {
      await _guard(
        'Discarding source snapshots',
        () => store.discard(store.runSnapshots(id)),
      );
      heartbeat?.cancel();
      run['finishedAt'] = DateTime.now().toUtc().toIso8601String();
      _save();
    }
  }

  /// Housekeeping must not fail a build; failures go to warnings.log.
  Future<void> _guard(String label, FutureOr<void> Function() action) async {
    try {
      await action();
    } catch (error, trace) {
      store.warningsFile.parent.createSync(recursive: true);
      store.warningsFile.writeAsStringSync(
        '${DateTime.now().toUtc().toIso8601String()} $label failed: $error\n$trace\n',
        mode: FileMode.append,
      );
    }
  }

  void _workerLog(String text) {
    File(
      p.join(work.path, 'worker.log'),
    ).writeAsStringSync('$text\n', mode: FileMode.append);
  }

  void _save() {
    run['heartbeatAt'] = DateTime.now().toUtc().toIso8601String();
    projectAtomicJson(store.runFile(id), run);
  }

  Future<void> _evict() async {
    ProjectBuildLimits limits;
    try {
      limits = store.limitsFile.existsSync()
          ? ProjectBuildLimits.fromJson(projectReadJson(store.limitsFile))
          : ProjectBuildLimits.defaults();
    } on FormatException {
      limits = ProjectBuildLimits.defaults();
    }
    List<String> evicted = await evictProjectWorkspaces(
      store,
      capBytes: limits.cacheGiB << 30,
      floorBytes: projectFreeSpaceFloorGiB << 30,
      inUse: <String>{
        for (String key in plan.keys)
          '${_folder(plan.projectFor(key).id)}/${plan.targetFor(key).id}',
      },
    );
    pruneProjectCheckouts(store, <String>{
      for (String id in _origins.keys) _folder(id),
    });
    if (evicted.isEmpty) return;
    _workerLog(
      'Evicted least recently built workspaces: ${evicted.join(', ')}',
    );
    await store.emptyTrash();
  }

  Future<void> _capture() async {
    List<String> requested = plan.keys.toList();
    Map<String, BuildProject> projects = <String, BuildProject>{
      ...plan.projects,
    };
    Map<String, String> previousHashes = <String, String>{};
    Directory declarations = Directory(
      p.join(work.path, 'declarations', 'sources'),
    );
    try {
      while (true) {
        plan = _replan(projects, requested);
        List<String> pending = <String>{
          for (String key in plan.keys)
            ...plan.sourcesFor(plan.projectFor(key).id),
        }.where((String id) => !_trees.containsKey(id)).toList();
        if (pending.isEmpty) break;
        List<String> stale = <String>[];
        for (String sourceId in pending) {
          if (cancelled) return;
          BuildProject source = projects[sourceId]!;
          ProjectSourceOrigin origin = await prepareProjectSource(
            store,
            source,
            source.source ?? ProjectSourceState(store).selection(source.id),
          );
          _origins[sourceId] = origin;
          ProjectSourceTree tree = await indexProjectSources(
            origin.directory,
            boundary: origin.boundary,
            cache: store.sourceIndex(origin.directory),
          );
          _trees[sourceId] = tree;
          _sourceHashes[sourceId] = tree.hash;
          if (source.definitionHash.isNotEmpty &&
              source.definitionHash != tree.definitionHash) {
            stale.add(sourceId);
          }
        }
        for (String sourceId in stale) {
          if (cancelled) return;
          try {
            BuildProject declared = (await _declare(
              projects[sourceId]!,
              projects,
            )).withSource(projects[sourceId]!.source);
            previousHashes[sourceId] = projects[sourceId]!.definitionHash;
            projects[sourceId] = declared;
          } catch (error, trace) {
            _declarationFailures[sourceId] = error;
            File log = _declarationLog(sourceId);
            log.parent.createSync(recursive: true);
            log.writeAsStringSync(
              '${projectErrorText(error)}\n',
              mode: FileMode.append,
            );
            _workerLog('$sourceId declaration: $error\n$trace');
          }
        }
      }
    } finally {
      if (declarations.existsSync()) await declarations.delete(recursive: true);
    }
    if (previousHashes.isNotEmpty) {
      run['projects'] = <Object?>[
        for (BuildProject project in projects.values) project.toJson(),
      ];
      // Declarations read from a branch or worktree stay out of the catalog,
      // which describes the working tree.
      Map<String, String> catalogHashes = <String, String>{
        for (MapEntry<String, String> entry in previousHashes.entries)
          if (_origins[entry.key]!.source.isWorkingTree) entry.key: entry.value,
      };
      if (catalogHashes.isNotEmpty) {
        await _registerDeclarations(catalogHashes, <BuildProject>[
          for (String id in catalogHashes.keys) projects[id]!,
        ]);
      }
      for (String id in previousHashes.keys) {
        if (catalogHashes.containsKey(id)) continue;
        await _retryLocked(
          'Source declaration of $id',
          () => ProjectSourceState(
            store,
          ).saveDeclaration(_origins[id]!.source.key, projects[id]!),
        );
      }
    }
    run['sources'] = <String, Object?>{
      for (MapEntry<String, ProjectSourceOrigin> entry in _origins.entries)
        entry.key: entry.value.source.toJson(),
    };
    run['targets'] = plan.keys;
    for (String key in plan.keys) {
      if (jobs.any((Map<String, Object?> job) => job['key'] == key)) continue;
      jobs.add(<String, Object?>{
        'key': key,
        'project': plan.projectFor(key).id,
        'target': plan.targetFor(key).id,
        'status': 'queued',
        'artifacts': <Object?>[],
      });
    }
    for (Map<String, Object?> job in jobs) {
      ProjectSourceOrigin? origin = _origins[job['project']];
      if (origin != null) job['source'] = origin.source.toJson();
    }
    Map<String, ProjectSourceInput> inputs = <String, ProjectSourceInput>{
      for (String key in plan.keys)
        for (ProjectSourceInput input in plan.inputsFor(
          plan.projectFor(key).id,
        ))
          input.key: input,
    };
    for (ProjectSourceInput input in inputs.values) {
      if (cancelled) return;
      ProjectSourceTree tree = await indexProjectSources(
        input.key,
        boundary: input.sourceRoot,
        filterSources: false,
        cache: store.sourceIndex(input.key),
      );
      _inputTrees[input.key] = tree;
      _inputHashes[input.key] = tree.hash;
    }
    await _snapshot();
    run['inputHashes'] = _inputHashes;
    run['sourceHashes'] = _sourceHashes;
    run['platform'] = '${Platform.operatingSystem}/${Platform.version}';
    _save();
  }

  /// Copies the captured files some target's workspace still lacks into the
  /// run, so edits made while earlier targets build cannot reach later ones.
  Future<void> _snapshot() async {
    Map<String, Set<String>> sources = <String, Set<String>>{};
    Map<String, Set<String>> inputs = <String, Set<String>>{};
    for (String key in plan.keys) {
      BuildProject project = plan.projectFor(key);
      ProjectWorkspace workspace = ProjectWorkspace(
        store,
        project.id,
        plan.targetFor(key).id,
        source: _sourceKey(project.id),
      );
      Map<String, Map<String, String>> installed = workspace.installedTrees();
      void need(Set<String> wanted, ProjectSourceTree tree, String path) {
        Map<String, String> record = installed[path] ?? <String, String>{};
        for (MapEntry<String, ProjectSourceFile> file in tree.files.entries) {
          if (!wanted.contains(file.key) &&
              !projectInstalledCurrent(
                p.join(workspace.tree, path, file.key),
                file.value,
                record[file.key],
              )) {
            wanted.add(file.key);
          }
        }
      }

      for (String sourceId in plan.sourcesFor(project.id)) {
        need(
          sources.putIfAbsent(sourceId, () => <String>{}),
          _trees[sourceId]!,
          plan.projects[sourceId]!.relativePath,
        );
      }
      for (ProjectSourceInput input in plan.inputsFor(project.id)) {
        need(
          inputs.putIfAbsent(input.key, () => <String>{}),
          _inputTrees[input.key]!,
          input.relativePath,
        );
      }
    }
    Directory snapshots = store.runSnapshots(id);
    for (MapEntry<String, Set<String>> entry in sources.entries) {
      if (cancelled) return;
      _trees[entry.key] = await snapshotProjectSources(
        _trees[entry.key]!,
        snapshots,
        entry.value,
      );
    }
    for (MapEntry<String, Set<String>> entry in inputs.entries) {
      if (cancelled) return;
      _inputTrees[entry.key] = await snapshotProjectSources(
        _inputTrees[entry.key]!,
        snapshots,
        entry.value,
      );
    }
  }

  Future<BuildProject> _declare(
    BuildProject source,
    Map<String, BuildProject> projects,
  ) async {
    Directory declarations = Directory(p.join(work.path, 'declarations'))
      ..createSync(recursive: true);
    String sources = p.join(declarations.path, 'sources');
    for (String id in _trees.keys) {
      String destination = p.join(sources, projects[id]!.relativePath);
      if (Directory(destination).existsSync()) continue;
      await syncProjectTree(_trees[id]!, destination);
    }
    File init = File(p.join(declarations.path, 'metadata.init.gradle'));
    if (!init.existsSync()) init.writeAsStringSync(projectMetadataInit);
    BuildProject declared = await readProjectDeclaration(
      sources: sources,
      relativePath: source.relativePath,
      sourceRoot: source.sourceRoot,
      init: init,
      log: _declarationLog(source.id),
      sourceHashes: <String, String>{
        for (String id in _sourceHashes.keys)
          Directory(
            p.join(sources, projects[id]!.relativePath),
          ).resolveSymbolicLinksSync(): _sourceHashes[id]!,
      },
      cancelled: () => cancelled,
      javaEnvironment: _javaHomes.gradleEnvironment,
    );
    if (declared.id != source.id) {
      throw StateError(
        '${source.relativePath} now declares project ${declared.id}; run projects scan to register it',
      );
    }
    return declared;
  }

  File _declarationLog(String id) =>
      File(p.join(work.path, 'declarations', '$id.log'));

  ProjectPlan _replan(
    Map<String, BuildProject> projects,
    List<String> requested,
  ) {
    List<String> declared = <String>[];
    for (String key in requested) {
      String projectId = key.split(':').first;
      String targetId = key.split(':').last;
      Object? failure = _declarationFailures[projectId];
      if (failure != null) {
        _reject(key, '$failure', _declarationLog(projectId));
      } else if (!projects[projectId]!.targets.any(
        (ProjectTarget target) => target.id == targetId,
      )) {
        Map<String, Object?> job = jobs.firstWhere(
          (Map<String, Object?> job) => job['key'] == key,
        );
        job['status'] = 'skipped';
        job['note'] = '$projectId no longer declares target $targetId';
        job['finishedAt'] = DateTime.now().toUtc().toIso8601String();
      } else {
        try {
          ProjectPlan(projects, <String>[key]);
          declared.add(key);
        } on FormatException catch (error) {
          _reject(key, 'Cannot plan $key: ${error.message}');
        }
      }
    }
    return ProjectPlan(projects, declared);
  }

  void _reject(String key, String error, [File? log]) {
    Map<String, Object?> job = jobs.firstWhere(
      (Map<String, Object?> job) => job['key'] == key,
    );
    if (job['status'] == 'failed') return;
    job['status'] = 'failed';
    job['error'] = error;
    if (log != null) job['logPath'] = log.path;
    job['finishedAt'] = DateTime.now().toUtc().toIso8601String();
  }

  Future<void> _registerDeclarations(
    Map<String, String> previousHashes,
    List<BuildProject> declared,
  ) => _retryLocked(
    'Catalog declarations',
    () => store.registerDeclarations(previousHashes, declared),
  );

  /// Runs [action], which takes the operation lock, retrying while another
  /// project command holds it. A lasting failure is only logged.
  Future<void> _retryLocked(
    String label,
    Future<void> Function() action,
  ) async {
    for (int attempt = 1; ; attempt++) {
      try {
        await action();
        return;
      } on FileSystemException catch (error, trace) {
        if (attempt < 40) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        File(p.join(work.path, 'worker.log')).writeAsStringSync(
          '$label were not updated: $error\n$trace\n',
          mode: FileMode.append,
        );
        return;
      }
    }
  }

  /// The resolved source key of a captured project; empty for the working
  /// tree.
  String _sourceKey(String project) => _origins[project]?.source.key ?? '';

  String _folder(String project) =>
      projectSourceFolder(project, _sourceKey(project));

  Future<void> _inspectTools() async {
    for (String tool in <String>['java', 'rustc', 'cargo']) {
      ProjectToolResult? result = await runProjectTool(tool, <String>[
        tool == 'java' ? '-version' : '--version',
      ]);
      _toolchain[tool] = switch (result) {
        null => 'unavailable',
        ProjectToolResult(timedOut: true) => 'timeout',
        ProjectToolResult(:int exitCode, :String output) => '$exitCode:$output',
      };
    }
    _toolchain['platform'] = '${Platform.operatingSystem}/${Platform.version}';
    _toolchain['javaInstallations'] = _javaHomes.fingerprint;
    List<String> environmentKeys =
        Platform.environment.keys
            .where(
              (String key) =>
                  <String>{
                    'JAVA_HOME',
                    'JAVA_EXECUTABLE',
                    'GRADLE_OPTS',
                    'JAVA_TOOL_OPTIONS',
                    'JDK_JAVA_OPTIONS',
                    '_JAVA_OPTIONS',
                    'PATH',
                    'RUSTFLAGS',
                    'RUSTDOCFLAGS',
                    'RUSTUP_TOOLCHAIN',
                    'CC',
                    'CXX',
                    'CFLAGS',
                    'CXXFLAGS',
                  }.contains(key) ||
                  key.startsWith('JAVA_HOME_') ||
                  key.startsWith('ORG_GRADLE_PROJECT_') ||
                  key.startsWith('CARGO_'),
            )
            .toList()
          ..sort();
    _toolchain['environment'] = projectDigest(<String, String?>{
      for (String key in environmentKeys) key: Platform.environment[key],
    });
    run['toolchain'] = _toolchain;
  }

  Future<void> _schedule() async {
    ProjectBuildLimits budget = ProjectBuildLimits(
      jobs: run['jobsLimit'] as int,
      memoryMiB: run['memoryMiB'] as int,
      workers: run['workers'] as int,
    );
    int memory = budget.memoryMiB;
    Map<String, Map<String, Object?>> byKey = <String, Map<String, Object?>>{
      for (Map<String, Object?> job in jobs) job['key'] as String: job,
    };
    Map<String, Duration> estimates = projectDurationEstimates(
      store.runs(),
      plan.keys,
    );
    Map<String, Duration> priorities = projectCriticalPaths(plan, estimates);
    Map<String, DateTime> started = <String, DateTime>{};
    while (_running.isNotEmpty ||
        jobs.any(
          (Map<String, Object?> job) =>
              projectActiveStates.contains(job['status']),
        )) {
      if (cancelled) {
        for (Map<String, Object?> job in jobs.where(
          (Map<String, Object?> job) => job['status'] == 'queued',
        )) {
          job['status'] = 'cancelled';
        }
      }
      DateTime now = DateTime.now();
      List<ProjectScheduleEntry> ready = <ProjectScheduleEntry>[];
      for (Map<String, Object?> job in jobs) {
        if (job['status'] != 'queued' || cancelled) continue;
        String key = job['key'] as String;
        ProjectTarget target = plan.targetFor(key);
        Set<String> dependencies = <String>{
          ...target.dependsOn,
          ...target.artifactProperties.values,
        };
        if (dependencies.any(
          (String key) => <String>{
            'failed',
            'blocked',
            'cancelled',
          }.contains(byKey[key]!['status']),
        )) {
          job['status'] = 'blocked';
          job['error'] = 'A required build did not succeed';
          continue;
        }
        if (dependencies.any(
          (String key) => byKey[key]!['status'] != 'succeeded',
        )) {
          continue;
        }
        if (target.memoryMiB > memory) {
          job['status'] = 'failed';
          job['error'] =
              'Target reserves ${target.memoryMiB} MiB; run budget is $memory MiB';
          continue;
        }
        ready.add(_scheduleEntry(key, estimates[key]!, priorities[key]!));
      }
      List<ProjectScheduleEntry> running = <ProjectScheduleEntry>[
        for (String key in _running.keys)
          _scheduleEntry(
            key,
            _remaining(estimates[key]!, now.difference(started[key]!)),
            Duration.zero,
          ),
      ];
      for (String key in projectScheduleStarts(
        budget: budget,
        running: running,
        ready: ready,
      )) {
        Map<String, Object?> job = byKey[key]!;
        ProjectTarget target = plan.targetFor(key);
        job['status'] = 'preparing';
        started[key] = now;
        _running[key] =
            _build(
              job,
              plan.projectFor(key),
              target,
              min(target.workers, budget.workers),
              byKey,
            ).whenComplete(() {
              _running.remove(key);
            });
      }
      _save();
      if (_running.isEmpty) {
        if (jobs.any((Map<String, Object?> job) => job['status'] == 'queued')) {
          throw StateError('No build can run within the selected resources');
        }
        break;
      }
      await Future.any(_running.values);
    }
  }

  ProjectScheduleEntry _scheduleEntry(
    String key,
    Duration duration,
    Duration priority,
  ) {
    ProjectTarget target = plan.targetFor(key);
    return ProjectScheduleEntry(
      key: key,
      memoryMiB: target.memoryMiB,
      workers: min(target.workers, run['workers'] as int),
      duration: duration,
      priority: priority,
    );
  }

  Duration _remaining(Duration estimate, Duration elapsed) =>
      elapsed >= estimate ? Duration.zero : estimate - elapsed;

  Future<void> _build(
    Map<String, Object?> job,
    BuildProject project,
    ProjectTarget target,
    int workers,
    Map<String, Map<String, Object?>> byKey,
  ) async {
    File log = File(p.join(work.path, 'logs', project.id, '${target.id}.log'));
    job['logPath'] = log.path;
    job['startedAt'] = DateTime.now().toUtc().toIso8601String();
    try {
      List<String> sources = plan.sourcesFor(project.id);
      sources.sort();
      String packaging = run['packaging'] as String? ?? 'compact';
      if (!<String>{'local', 'compact'}.contains(packaging)) {
        throw const FormatException('Packaging must be local or compact');
      }
      List<ProjectSourceInput> inputs = plan.inputsFor(project.id);
      String fingerprint = projectDigest(<String, Object?>{
        'packaging': packaging,
        'buildProperties': projectBuildProperties,
        'inputs': <String, String>{
          for (ProjectSourceInput input in inputs)
            input.relativePath: _inputHashes[input.key]!,
        },
        'sources': <String, Object?>{
          for (String source in sources)
            source: <String, Object?>{
              'hash': _sourceHashes[source]!,
              'path': plan.projects[source]!.relativePath,
            },
        },
        'target': target.toJson(),
        'testBudget': projectBudgetInit,
        'toolchain': _toolchain,
        'dependencies': <String, Object?>{
          for (String dependency in <String>{
            ...target.dependsOn,
            ...target.artifactProperties.values,
          })
            dependency: <Object?>[
              for (Map<String, Object?> artifact
                  in (byKey[dependency]!['artifacts'] as List<Object?>).map(
                    projectObject,
                  ))
                <String, Object?>{
                  'sha256': artifact['sha256'],
                  'role': artifact['role'],
                  'platforms': artifact['platforms'],
                },
            ],
        },
      });
      job['fingerprint'] = fingerprint;
      if (run['changed'] == true && await _reuse(job, fingerprint, log)) {
        return;
      }
      ProjectWorkspace workspace = ProjectWorkspace(
        store,
        project.id,
        target.id,
        source: _sourceKey(project.id),
      );
      job['currentTask'] = 'Syncing sources';
      await workspace.sync(<String, ProjectSourceTree>{
        for (String sourceId in sources)
          plan.projects[sourceId]!.relativePath: _trees[sourceId]!,
        for (ProjectSourceInput input in inputs)
          input.relativePath: _inputTrees[input.key]!,
      });
      log.parent.createSync(recursive: true);
      for (String sourceId in sources) {
        ProjectSourceOrigin origin = _origins[sourceId]!;
        String? head = origin.gitHead;
        String? repository = origin.gitDirectory;
        if (head == null || repository == null) continue;
        String? note = await workspace.attachGit(
          repository,
          plan.projects[sourceId]!.relativePath,
          head,
        );
        if (note != null) {
          log.writeAsStringSync('$note\n', mode: FileMode.append);
        }
      }
      String directory = p.join(workspace.tree, project.relativePath);
      List<String> args = <String>[
        ...target.tasks,
        for (MapEntry<String, String> property
            in projectBuildProperties.entries)
          '-P${property.key}=${property.value}',
        ...target.arguments,
        '--no-daemon',
        '--build-cache',
        '-PcompactRelease=${packaging == 'compact'}',
        '--console=plain',
        '--max-workers=$workers',
        '--init-script',
        budgetInit.path,
        ...localSourceArguments(workspace.tree),
        ..._javaHomes.gradleArguments,
        '-PmultiplexorSandbox=true',
      ];
      for (MapEntry<String, String> property
          in target.artifactProperties.entries) {
        List<Object?> artifacts =
            byKey[property.value]!['artifacts'] as List<Object?>;
        List<Map<String, Object?>> api = artifacts
            .map(projectObject)
            .where((Map<String, Object?> artifact) => artifact['role'] == 'api')
            .toList();
        if (api.length != 1) {
          throw StateError(
            '${property.value} must produce exactly one API artifact',
          );
        }
        args.add('-P${property.key}=${api.single['file']}');
      }
      if (!_javaHomes.hasJava(target.java)) {
        log.writeAsStringSync(
          'Java ${target.java} was not found; using the default Java. Set JAVA_HOME_${target.java} to choose one.\n',
          mode: FileMode.append,
        );
      }
      if (cancelled) {
        job['status'] = 'cancelled';
        return;
      }
      job['status'] = 'running';
      _save();
      ProjectProcessResult result = await runProjectProcess(
        executable: p.join(
          directory,
          Platform.isWindows ? 'gradlew.bat' : 'gradlew',
        ),
        arguments: args,
        directory: directory,
        log: log,
        cancelled: () => cancelled,
        environment: <String, String>{
          ..._javaHomes.gradleEnvironmentFor(target.java),
          'MULTIPLEXOR_TEST_FORKS': '$workers',
          'MULTIPLEXOR_SOURCE_HASHES': jsonEncode(<String, String>{
            for (String source in sources)
              Directory(
                p.join(workspace.tree, plan.projects[source]!.relativePath),
              ).resolveSymbolicLinksSync(): _sourceHashes[source]!,
          }),
        },
        onLine: (String line) {
          if (line.startsWith('> Task ')) {
            job['currentTask'] = line.substring(7);
          }
        },
      );
      job['exitCode'] = result.exitCode;
      await _guard('Recording workspace size', workspace.recordBuild);
      if (cancelled || result.exitCode == 130) {
        job['status'] = 'cancelled';
        return;
      }
      if (result.exitCode != 0) {
        job['status'] = 'failed';
        job['error'] =
            projectGradleFailure(result.lines) ??
            'Gradle exited ${result.exitCode}; see ${log.path}';
        return;
      }
      String root = Directory(workspace.tree).resolveSymbolicLinksSync();
      List<Map<String, Object?>> built = <Map<String, Object?>>[];
      for (ProjectArtifact artifact in target.artifacts) {
        File source = File(p.join(directory, artifact.path));
        if (!source.existsSync() ||
            source.lengthSync() == 0 ||
            !p.isWithin(root, source.resolveSymbolicLinksSync())) {
          throw StateError(
            'Missing or invalid declared artifact: ${artifact.path}',
          );
        }
        built.add(<String, Object?>{
          ...artifact.toJson(),
          'source': source.path,
          'project': project.id,
          'target': target.id,
        });
      }
      job['artifacts'] = await store.retainArtifacts(
        project.id,
        target.id,
        runId: id,
        fingerprint: fingerprint,
        artifacts: built,
        source:
            _origins[project.id]?.source ?? const ProjectSource.workingTree(),
      );
      job['status'] = 'succeeded';
    } catch (error, trace) {
      job['status'] = cancelled ? 'cancelled' : 'failed';
      job['error'] = projectErrorText(error);
      log.parent.createSync(recursive: true);
      log.writeAsStringSync(
        '${projectErrorText(error)}\n',
        mode: FileMode.append,
      );
      _workerLog('${job['key']}: $error\n$trace');
    } finally {
      if (job['status'] == 'succeeded' && !cancelled) {
        _save();
        await _deliver(job, log);
      }
      job['finishedAt'] = DateTime.now().toUtc().toIso8601String();
      _save();
    }
  }

  Future<void> _deliver(Map<String, Object?> job, File log) async {
    List<Map<String, Object?>> deliveries = <Map<String, Object?>>[];
    job['deliveries'] = deliveries;
    job['deliveryStatus'] = 'running';
    ProjectDeployment deployment = ProjectDeployment(store, remote: _remote);
    try {
      for (Map<String, Object?> destination in deployment.destinations()) {
        if (cancelled) break;
        if (!projectDestinationAuto(destination)) continue;
        String name = destination['name'] as String;
        job['currentTask'] = 'Delivering to $name';
        try {
          Map<String, Object?> result = await deployment.deploy(
            id,
            name,
            targets: <String>[job['key'] as String],
            automatic: true,
          );
          deliveries.add(<String, Object?>{'status': 'succeeded', ...result});
          log.writeAsStringSync(
            'Delivery to $name: ${result['status'] ?? 'succeeded'}'
            '${result['uploaded'] is List<Object?> ? ' (uploaded ${(result['uploaded'] as List<Object?>).join(', ')} to ${result['server']})' : ''}\n',
            mode: FileMode.append,
          );
        } catch (error, trace) {
          deliveries.add(<String, Object?>{
            'destination': name,
            'status': 'failed',
            'error': projectErrorText(error),
          });
          job['deliveryWarning'] =
              'Delivery to $name failed: ${projectErrorText(error)}';
          log.writeAsStringSync(
            '${job['deliveryWarning']}\n',
            mode: FileMode.append,
          );
          _workerLog('${job['key']} delivery to $name: $error\n$trace');
        }
        _save();
      }
    } catch (error, trace) {
      job['deliveryWarning'] =
          'Automatic delivery failed: ${projectErrorText(error)}';
      log.parent.createSync(recursive: true);
      log.writeAsStringSync(
        '${job['deliveryWarning']}\n',
        mode: FileMode.append,
      );
      _workerLog('${job['key']} delivery: $error\n$trace');
    }
    job['deliveryStatus'] = job['deliveryWarning'] != null
        ? 'failed'
        : deliveries.any(
            (Map<String, Object?> item) => item['status'] == 'succeeded',
          )
        ? 'succeeded'
        : 'skipped';
    job['currentTask'] = switch (job['deliveryStatus']) {
      'failed' => 'Delivery failed',
      'succeeded' => 'Build and delivery complete',
      _ => 'Build complete',
    };
    if (job['reusedFrom'] != null) {
      job['currentTask'] = job['deliveryStatus'] == 'succeeded'
          ? 'Sources unchanged; copied the last build to its destinations'
          : job['deliveryStatus'] == 'failed'
          ? 'Sources unchanged; delivery of the last build failed'
          : 'Sources unchanged; kept the last build';
    }
  }

  /// Reuses the retained outputs of the target's last success when they were
  /// built from identical inputs and are still intact.
  Future<bool> _reuse(
    Map<String, Object?> job,
    String fingerprint,
    File log,
  ) async {
    String project = job['project'] as String;
    String target = job['target'] as String;
    String source = _sourceKey(project);
    Map<String, Object?>? record = store.retainedRecord(
      project,
      target,
      source: source,
    );
    if (record == null || record['fingerprint'] != fingerprint) return false;
    String retained = store
        .artifactDirectory(project, target, source: source)
        .path;
    List<Map<String, Object?>> artifacts =
        (record['artifacts'] as List<Object?>).map(projectObject).toList();
    for (Map<String, Object?> artifact in artifacts) {
      Object? path = artifact['file'];
      if (path is! String) return false;
      File file = File(path);
      if (!file.existsSync() ||
          !p.isWithin(retained, path) ||
          file.lengthSync() != artifact['size'] ||
          await projectFileHash(file) != artifact['sha256']) {
        return false;
      }
    }
    job['status'] = 'succeeded';
    job['artifacts'] = artifacts;
    job['reusedFrom'] = record['runId'];
    log.parent.createSync(recursive: true);
    log.writeAsStringSync(
      'Reused verified artifacts from ${record['runId']}\n',
    );
    return true;
  }
}
