import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'project_build_limits.dart';
import 'project_deployment.dart';
import 'project_files.dart';
import 'project_initializer.dart';
import 'project_model.dart';
import 'project_process.dart';
import 'project_store.dart';
import 'project_worker.dart';

class ProjectBuildService {
  ProjectBuildService({required String rootDirectory})
    : store = ProjectStore(rootDirectory);

  final ProjectStore store;

  ProjectBuildLimits limits() => store.limitsFile.existsSync()
      ? ProjectBuildLimits.fromJson(projectReadJson(store.limitsFile))
      : ProjectBuildLimits.defaults();

  List<BuildProject>? _catalogSource;
  List<Map<String, Object?>> _catalog = const <Map<String, Object?>>[];

  /// The catalog as JSON maps; the same list until the catalog changes.
  List<Map<String, Object?>> catalog() {
    List<BuildProject> projects = store.projects();
    if (!identical(projects, _catalogSource)) {
      _catalogSource = projects;
      _catalog = List<Map<String, Object?>>.unmodifiable(
        projects.map((BuildProject project) => project.toJson()),
      );
    }
    return _catalog;
  }

  List<Map<String, Object?>> destinations() =>
      ProjectDeployment(store).destinations();

  Map<String, Object?> status([String? id]) {
    List<Map<String, Object?>> runs = id == null
        ? store.runs()
        : <Map<String, Object?>>[projectReadJson(store.runFile(id))];
    bool worker = store.workerAlive();
    bool expired(Map<String, Object?> run) =>
        projectActiveStates.contains(run['status']) &&
        DateTime.now().difference(
              DateTime.parse(
                (run['heartbeatAt'] ?? run['createdAt']) as String,
              ),
            ) >
            const Duration(seconds: 45) &&
        !(run['status'] == 'queued' && worker);
    // Stored runs are shared with the store's cache, so expired ones are
    // reported through copies.
    if (runs.any(expired)) {
      runs = <Map<String, Object?>>[
        for (Map<String, Object?> run in runs)
          expired(run)
              ? <String, Object?>{
                  ...run,
                  'status': 'interrupted',
                  'error': 'Build worker heartbeat expired',
                }
              : run,
      ];
    }
    List<Map<String, Object?>> active = runs
        .where(
          (Map<String, Object?> run) =>
              projectActiveStates.contains(run['status']),
        )
        .toList();
    return <String, Object?>{
      'runs': runs,
      'activeRunId':
          (active
              .where((Map<String, Object?> run) => run['status'] != 'queued')
              .firstOrNull ??
          active.lastOrNull)?['id'],
    };
  }

  Future<int> command(
    List<String> arguments, {
    required void Function(String) output,
    required void Function(String) error,
  }) async {
    try {
      ProjectArguments args = ProjectArguments(arguments);
      switch (args.command) {
        case 'init':
          Map<String, Object?> initialized = ProjectInitializer().initialize(
            args.requiredPosition(0),
            id: args.option('id'),
            name: args.option('name'),
            java: args.option('java') == null ? null : args.integer('java', 25),
            apply: args.flag('apply'),
          );
          _emit(initialized, args, output);
          return 0;
        case 'limits':
          ProjectBuildLimits configured = await _configureLimits(args);
          _emit(configured.toJson(), args, output);
          return 0;
        case 'scan':
          List<BuildProject> projects = await store.locked(
            () => store.scan(
              args.requiredPosition(0),
              args.flag('json') ? error : output,
              concurrency: limits().jobs,
            ),
          );
          _emit(
            <String, Object?>{
              'projects': projects
                  .map((BuildProject project) => project.toJson())
                  .toList(),
            },
            args,
            output,
          );
          return 0;
        case 'list':
          _emit(<String, Object?>{'projects': catalog()}, args, output);
          return 0;
        case 'plan':
          ProjectPlan plan = _plan(args);
          _emit(
            <String, Object?>{
              'targets': plan.keys,
              'projects': plan.projects.values
                  .map((BuildProject project) => project.toJson())
                  .toList(),
            },
            args,
            output,
          );
          return 0;
        case 'build':
          ProjectPlan plan = _plan(args);
          String id = await _start(plan, args);
          _emit(<String, Object?>{'id': id, 'status': 'queued'}, args, output);
          return args.flag('wait') ? await _wait(id) : 0;
        case 'retry':
          String previous = args.requiredPosition(0);
          Map<String, Object?> old = (status(previous)['runs'] as List<Object?>)
              .map(projectObject)
              .single;
          if (projectActiveStates.contains(old['status'])) {
            throw StateError('This build is still active');
          }
          String id = await _start(_retryPlan(old), args, previous: old);
          _emit(<String, Object?>{'id': id, 'retryOf': previous}, args, output);
          return args.flag('wait') ? await _wait(id) : 0;
        case 'worker':
          String id = args.requiredPosition(0);
          return await ProjectWorker(
            store,
            projectReadJson(store.runFile(id)),
          ).execute();
        case 'status':
          _emit(status(args.positions.firstOrNull), args, output);
          return 0;
        case 'cancel':
          String id = args.requiredPosition(0);
          if (!store.runFile(id).existsSync()) {
            throw FormatException('Unknown run: $id');
          }
          Map<String, Object?> selected = (status(id)['runs'] as List<Object?>)
              .map(projectObject)
              .single;
          if (selected['status'] == 'interrupted') {
            await store.locked(() => _recoverInterrupted(cancelId: id));
          } else {
            if (!projectActiveStates.contains(selected['status'])) {
              throw StateError('This build is not active');
            }
            store.cancelFile(id).writeAsStringSync('cancel\n', flush: true);
          }
          output('Cancellation requested for $id');
          return 0;
        case 'kill':
          String id = args.requiredPosition(0);
          if (!store.runFile(id).existsSync()) {
            throw FormatException('Unknown run: $id');
          }
          await store.locked(() => _kill(id));
          output('Killed and trashed $id');
          return 0;
        case 'logs':
          return await _logs(args, output);
        case 'destinations':
          _emit(
            <String, Object?>{'destinations': destinations()},
            args,
            output,
          );
          return 0;
        case 'destination':
          if (args.flag('remove')) {
            if (args.flag('dropins') ||
                args.flag('restart') ||
                <String>[
                  'path',
                  'platform',
                  'mc',
                  'instance',
                  'server',
                  'connection',
                  'dir',
                  'auto',
                ].any((String name) => args.option(name) != null)) {
              throw const FormatException(
                'Choose --remove or destination settings',
              );
            }
            Map<String, Object?> removed = await ProjectDeployment(
              store,
            ).remove(args.requiredPosition(0));
            _emit(<String, Object?>{'removed': removed}, args, output);
            return 0;
          }
          Map<String, Object?> result = await ProjectDeployment(store)
              .configure(
                args.requiredPosition(0),
                path: args.option('path'),
                platform: args.option('platform'),
                minecraft: args.option('mc'),
                instance: args.option('instance'),
                dropins: args.flag('dropins'),
                remoteServer: args.option('server'),
                connection: args.option('connection'),
                remoteDirectory: args.option('dir'),
                restart: args.flag('restart'),
                auto: switch (args.option('auto')) {
                  null => null,
                  'on' => true,
                  'off' => false,
                  String value => throw FormatException(
                    '--auto expects on or off, not $value',
                  ),
                },
              );
          _emit(result, args, output);
          return 0;
        case 'deploy':
          String? target = args.option('target');
          String? targets = args.option('targets');
          if (target != null && targets != null) {
            throw const FormatException('Choose --target or --targets');
          }
          Map<String, Object?> result = await ProjectDeployment(store).deploy(
            args.positions.firstOrNull,
            args.option('to') ??
                (throw const FormatException('Missing --to destination')),
            targets: targets != null
                ? _targetSelection('targets', targets)
                : target == null
                ? null
                : <String>[target],
            preview: args.flag('preview'),
          );
          _emit(result, args, output);
          return 0;
        default:
          throw FormatException('Unknown projects command: ${args.command}');
      }
    } on FormatException catch (failure) {
      error(failure.message);
      return 2;
    } catch (failure, trace) {
      error(projectErrorText(failure));
      if (arguments.firstOrNull == 'worker') error('$trace');
      return 1;
    }
  }

  Future<ProjectBuildLimits> _configureLimits(ProjectArguments args) async {
    if (<String>[
      'jobs',
      'memory',
      'workers',
      'cache-size',
    ].every((String name) => args.option(name) == null)) {
      return limits();
    }
    return store.locked(() async {
      ProjectBuildLimits current = limits();
      ProjectBuildLimits configured = ProjectBuildLimits(
        jobs: args.integer('jobs', current.jobs),
        memoryMiB: args.integer('memory', current.memoryMiB),
        workers: args.integer('workers', current.workers),
        cacheGiB: args.integer('cache-size', current.cacheGiB),
      );
      projectAtomicJson(store.limitsFile, configured.toJson());
      return configured;
    });
  }

  /// Plans the targets of [old] that did not finish, from the current catalog
  /// so the retry builds today's sources and declarations.
  ProjectPlan _retryPlan(Map<String, Object?> old) {
    Map<String, BuildProject> projects = <String, BuildProject>{
      for (Object? item in old['projects'] as List<Object?>? ?? <Object?>[])
        BuildProject.fromJson(projectObject(item)).id: BuildProject.fromJson(
          projectObject(item),
        ),
      for (BuildProject project in store.projects()) project.id: project,
    };
    List<String> unfinished = <String>[
      for (Object? item in old['jobs'] as List<Object?>)
        if (<String>{
          'failed',
          'blocked',
          'interrupted',
          'cancelled',
          ...projectActiveStates,
        }.contains(projectObject(item)['status']))
          projectObject(item)['key'] as String,
    ];
    if (unfinished.isEmpty) {
      throw FormatException(
        'Every target of ${old['id']} finished; nothing to retry',
      );
    }
    List<String> declared = unfinished.where((String key) {
      List<String> parts = key.split(':');
      return projects[parts.first]?.targets.any(
            (ProjectTarget target) => target.id == parts.last,
          ) ??
          false;
    }).toList();
    if (declared.isEmpty) {
      throw const FormatException(
        'The catalog no longer declares these targets; run projects scan',
      );
    }
    return ProjectPlan(projects, declared);
  }

  Future<bool> clearCache() => store.locked(() async {
    if (status()['activeRunId'] != null) return false;
    store.clearCache();
    await store.emptyTrash();
    return true;
  });

  ProjectPlan _plan(ProjectArguments args) {
    List<BuildProject> projects = store.projects();
    if (projects.isEmpty) {
      throw const FormatException(
        'Register projects with projects scan <source-directory>',
      );
    }
    Map<String, BuildProject> catalog = <String, BuildProject>{
      for (BuildProject project in projects) project.id: project,
    };
    String? explicitTargets = args.option('targets');
    if (explicitTargets != null) {
      if (args.positions.isNotEmpty ||
          args.flag('all') ||
          args.option('target') != null ||
          args.flag('all-targets')) {
        throw const FormatException(
          'Choose --targets or a project, --all, --target, or --all-targets',
        );
      }
      List<String> keys = _targetSelection('targets', explicitTargets);
      for (String key in keys) {
        List<String> parts = key.split(':');
        if (parts.length != 2 || parts.any((String part) => part.isEmpty)) {
          throw const FormatException('--targets requires project:target IDs');
        }
        for (String part in parts) {
          projectIdentifier(part);
        }
      }
      return ProjectPlan(catalog, keys);
    }
    String? selection = args.positions.firstOrNull?.toLowerCase();
    if (args.flag('all') && selection != null) {
      throw const FormatException('Choose a project or --all');
    }
    if (selection == null && !args.flag('all')) {
      throw const FormatException('Choose a project or --all');
    }
    List<BuildProject> selected = projects
        .where(
          (BuildProject project) =>
              args.flag('all') ||
              project.id == selection ||
              project.name.toLowerCase() == selection,
        )
        .toList();
    if (selected.isEmpty) throw FormatException('Unknown project: $selection');
    String? target = args.option('target');
    if (target != null && args.flag('all-targets')) {
      throw const FormatException('Choose --target or --all-targets');
    }
    List<String>? targets = target == null
        ? null
        : _targetSelection('target', target);
    return ProjectPlan(catalog, <String>[
      for (BuildProject project in selected)
        if (targets != null)
          for (String id in targets) '${project.id}:${project.target(id).id}'
        else
          for (ProjectTarget target in project.targets)
            '${project.id}:${target.id}',
    ]);
  }

  List<String> _targetSelection(String option, String value) {
    List<String> targets = value
        .split(',')
        .map((String id) => id.trim())
        .toList();
    if (targets.any((String id) => id.isEmpty)) {
      throw FormatException(
        '--$option requires non-empty target IDs separated by commas',
      );
    }
    if (targets.toSet().length != targets.length) {
      throw FormatException('--$option contains duplicate target IDs');
    }
    return targets;
  }

  Future<String> _start(
    ProjectPlan plan,
    ProjectArguments args, {
    Map<String, Object?>? previous,
  }) => store.locked(() async {
    await _recoverInterrupted();
    ProjectBuildLimits configured = previous == null
        ? limits()
        : ProjectBuildLimits(
            jobs: previous['jobsLimit'] as int,
            memoryMiB: previous['memoryMiB'] as int,
            workers: previous['workers'] as int,
          );
    int jobs = args.integer('jobs', configured.jobs);
    int memory = args.integer('memory', configured.memoryMiB);
    int workers = args.integer('workers', configured.workers);
    String packaging =
        args.option('packaging') ??
        previous?['packaging'] as String? ??
        'compact';
    if (!<String>{'local', 'compact'}.contains(packaging)) {
      throw const FormatException('Packaging must be local or compact');
    }
    for (String key in plan.keys) {
      if (plan.targetFor(key).memoryMiB > memory) {
        throw FormatException(
          '$key needs ${plan.targetFor(key).memoryMiB} MiB; increase --memory',
        );
      }
    }
    String id = 'run-${DateTime.now().toUtc().microsecondsSinceEpoch}-$pid';
    List<Map<String, Object?>> jobsState = <Map<String, Object?>>[
      for (String key in plan.keys)
        <String, Object?>{
          'key': key,
          'project': plan.projectFor(key).id,
          'target': plan.targetFor(key).id,
          'status': 'queued',
          'artifacts': <Object?>[],
        },
    ];
    Map<String, Object?> run = <String, Object?>{
      'schema': 1,
      'id': id,
      'status': 'queued',
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'projects': plan.projects.values
          .map((BuildProject project) => project.toJson())
          .toList(),
      'targets': plan.keys,
      'jobs': jobsState,
      'jobsLimit': jobs,
      'memoryMiB': memory,
      'workers': workers,
      'packaging': packaging,
      'changed': args.flag('changed') || previous != null,
      'retryOf': ?previous?['id'],
    };
    projectAtomicJson(store.runFile(id), run);
    try {
      await _startWorker(id);
    } catch (failure) {
      run['status'] = 'failed';
      run['error'] = '$failure';
      projectAtomicJson(store.runFile(id), run);
      rethrow;
    }
    return id;
  });

  Future<void> _startWorker(String id) => Process.start(
    Platform.resolvedExecutable,
    projectExecutableArguments(<String>[
      '--root',
      store.workspace,
      'projects',
      'worker',
      id,
    ]),
    workingDirectory: store.workspace,
    mode: ProcessStartMode.detached,
    environment: <String, String>{...Platform.environment}
      ..remove('GIT_CONFIG_COUNT'),
    includeParentEnvironment: false,
  );

  /// Kills run [id] without waiting for Gradle, then removes its record,
  /// logs and scratch. The worker dies with a run it is building, so a new
  /// one takes over any runs queued behind it.
  Future<void> _kill(String id) async {
    Map<String, Object?> run = projectReadJson(store.runFile(id));
    if (!<Object?>{
      ...projectActiveStates,
      'interrupted',
    }.contains(run['status'])) {
      throw StateError('This build is not active');
    }
    store.cancelFile(id).writeAsStringSync('kill\n', flush: true);
    Object? worker = run['workerPid'];
    bool building = run['status'] == 'preparing' || run['status'] == 'running';
    if (building && worker is int && store.workerAlive()) {
      Object? owner;
      try {
        owner = projectReadJson(store.workerFile)['pid'];
      } on FileSystemException {
        owner = null;
      }
      if (owner == worker) {
        Process.killPid(worker, ProcessSignal.sigkill);
        await _awaitWorkerExit();
        if (store.workerFile.existsSync()) store.workerFile.deleteSync();
      }
    }
    for (Map<String, Object?> job in (run['jobs'] as List<Object?>).map(
      projectObject,
    )) {
      String? log = job['logPath'] as String?;
      if (log != null) await stopRecordedProjectProcess(File(log), force: true);
    }
    store.discard(store.runWork(id));
    store.runFile(id).parent.deleteSync(recursive: true);
    await store.emptyTrash();
    if (store.workerAlive()) return;
    Map<String, Object?>? queued = store
        .runs()
        .reversed
        .where((Map<String, Object?> item) => item['status'] == 'queued')
        .firstOrNull;
    if (queued != null) await _startWorker(queued['id'] as String);
  }

  /// The worker holds worker.lock for as long as it lives.
  Future<void> _awaitWorkerExit() async {
    RandomAccessFile ownership = File(
      p.join(store.directory.path, 'worker.lock'),
    ).openSync(mode: FileMode.append);
    try {
      DateTime deadline = DateTime.now().add(const Duration(seconds: 10));
      while (true) {
        try {
          ownership.lockSync(FileLock.exclusive);
          return;
        } on FileSystemException {
          if (DateTime.now().isAfter(deadline)) {
            throw StateError('The build worker did not stop');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }
    } finally {
      ownership.closeSync();
    }
  }

  /// Marks runs whose worker died as interrupted. A live worker owns the
  /// queue, so its runs are left alone.
  Future<void> _recoverInterrupted({String? cancelId}) async {
    store.directory.createSync(recursive: true);
    RandomAccessFile ownership = File(
      p.join(store.directory.path, 'worker.lock'),
    ).openSync(mode: FileMode.append);
    try {
      if (!await _lockWorker(ownership)) {
        if (cancelId != null) {
          throw StateError('A build worker still owns this workspace');
        }
        return;
      }
      for (Map<String, Object?> stored in store.runs()) {
        if (!projectActiveStates.contains(stored['status'])) continue;
        String previousId = stored['id'] as String;
        DateTime last = DateTime.parse(
          (stored['heartbeatAt'] ?? stored['createdAt']) as String,
        );
        if (DateTime.now().difference(last) <= const Duration(seconds: 45)) {
          continue;
        }
        // A fresh copy: the store's cached records must not change in place.
        Map<String, Object?> previous = projectReadJson(
          store.runFile(previousId),
        );
        for (Map<String, Object?> job
            in (previous['jobs'] as List<Object?>).map(projectObject)) {
          String? log = job['logPath'] as String?;
          if (log != null) await stopRecordedProjectProcess(File(log));
          if (projectActiveStates.contains(job['status'])) {
            job['status'] = previousId == cancelId
                ? 'cancelled'
                : 'interrupted';
          }
          // The jar was built; only its delivery stopped with the worker.
          if (job['deliveryStatus'] == 'running') {
            job['deliveryStatus'] = 'failed';
            job['deliveryWarning'] =
                'Delivery was interrupted when the build worker stopped';
            job['currentTask'] = 'Delivery failed';
          }
        }
        previous['status'] = previousId == cancelId
            ? 'cancelled'
            : 'interrupted';
        previous['finishedAt'] = DateTime.now().toUtc().toIso8601String();
        previous['error'] = 'Build worker heartbeat expired';
        projectAtomicJson(store.runFile(previousId), previous);
      }
    } finally {
      ownership.closeSync();
    }
  }

  /// A finishing worker still holds the lock briefly after its last status
  /// write, so wait a few seconds unless a worker is clearly busy.
  Future<bool> _lockWorker(RandomAccessFile ownership) async {
    DateTime deadline = DateTime.now().add(
      store.workerAlive() ? Duration.zero : const Duration(seconds: 5),
    );
    while (true) {
      try {
        ownership.lockSync(FileLock.exclusive);
        return true;
      } on FileSystemException {
        if (!DateTime.now().isBefore(deadline)) return false;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  Future<int> _wait(String id) async {
    while (true) {
      Map<String, Object?> run = (status(id)['runs'] as List<Object?>)
          .map(projectObject)
          .single;
      if (!projectActiveStates.contains(run['status'])) {
        return run['status'] == 'succeeded' ? 0 : 1;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  Future<int> _logs(ProjectArguments args, void Function(String) output) async {
    String id = args.requiredPosition(0);
    Map<String, int> offsets = <String, int>{};
    do {
      Map<String, Object?> run = (status(id)['runs'] as List<Object?>)
          .map(projectObject)
          .single;
      for (Map<String, Object?> job in (run['jobs'] as List<Object?>).map(
        projectObject,
      )) {
        if (args.option('target') != null &&
            args.option('target') != job['target'] &&
            args.option('target') != job['key']) {
          continue;
        }
        String? path = job['logPath'] as String?;
        if (path == null || !File(path).existsSync()) continue;
        RandomAccessFile file = File(path).openSync();
        try {
          file.setPositionSync(offsets[path] ?? 0);
          int remaining = file.lengthSync() - file.positionSync();
          while (remaining > 0) {
            List<int> bytes = file.readSync(min(65536, remaining));
            if (bytes.isEmpty) break;
            output(
              '[${job['key']}] ${utf8.decode(bytes, allowMalformed: true)}',
            );
            remaining -= bytes.length;
          }
          offsets[path] = file.positionSync();
        } finally {
          file.closeSync();
        }
      }
      if (!args.flag('follow') ||
          !projectActiveStates.contains(run['status'])) {
        return 0;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    } while (true);
  }

  void _emit(
    Map<String, Object?> value,
    ProjectArguments args,
    void Function(String) output,
  ) {
    output(
      args.flag('json')
          ? jsonEncode(value)
          : const JsonEncoder.withIndent('  ').convert(value),
    );
  }
}

List<String> projectExecutableArguments(List<String> args) => <String>[
  if (Platform.script.scheme == 'file' &&
      Platform.script.path.endsWith('.dart'))
    Platform.script.toFilePath(),
  ...args,
];

class ProjectArguments {
  ProjectArguments(List<String> arguments)
    : command = arguments.firstOrNull ?? 'list' {
    for (int index = 1; index < arguments.length; index++) {
      String item = arguments[index];
      if (!item.startsWith('--')) {
        positions.add(item);
        continue;
      }
      String key = item.substring(2);
      int equals = key.indexOf('=');
      if (equals >= 0) {
        values[key.substring(0, equals)] = key.substring(equals + 1);
        continue;
      }
      if (<String>{
        'all',
        'all-targets',
        'wait',
        'json',
        'follow',
        'preview',
        'dropins',
        'changed',
        'remove',
        'apply',
        'restart',
      }.contains(key)) {
        values[key] = 'true';
      } else {
        if (++index >= arguments.length || arguments[index].startsWith('--')) {
          throw FormatException('Missing value for --$key');
        }
        values[key] = arguments[index];
      }
    }
  }
  final String command;
  final List<String> positions = <String>[];
  final Map<String, String> values = <String, String>{};
  String requiredPosition(int index) => positions.length > index
      ? positions[index]
      : throw FormatException('Missing argument for projects $command');
  String? option(String key) => values[key];
  bool flag(String key) => values[key] == 'true';
  int integer(String key, int fallback) {
    if (values[key] == null) return fallback;
    int? value = int.tryParse(values[key]!);
    if (value == null || value < 1) {
      throw FormatException('--$key expects a positive integer');
    }
    return value;
  }
}
