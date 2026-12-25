import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../models/consumer_profile.dart';
import '../../utils/async_work_pool.dart';
import '../../utils/process_runner.dart';
import '../consumer_service.dart';
import '../machines/machine.dart';
import '../machines/machine_commands.dart';
import '../machines/machine_connection.dart';
import '../machines/machine_links.dart';
import '../machines/machine_protocol.dart';
import '../machines/machine_store.dart';
import '../manager_context.dart';
import '../native_command_service.dart';
import '../pterodactyl/pterodactyl_models.dart';
import 'project_files.dart';
import 'project_model.dart';
import 'project_remote.dart';
import 'project_store.dart';

/// Whether builds deliver to [destination] on their own; on unless turned off.
bool projectDestinationAuto(Map<String, Object?> destination) =>
    destination['auto'] != false;

/// The artifacts to deliver and those that do not fit the destination.
typedef _Selection = (List<Map<String, Object?>>, List<Map<String, Object?>>);

class ProjectDeployment {
  ProjectDeployment(
    this.store, {
    void Function(File, String)? moveFile,
    ProjectRemote? remote,
    MachineLinks? machines,
  }) : _moveFile = moveFile ?? moveProjectFile,
       _remoteOverride = remote,
       _machinesOverride = machines;

  final ProjectStore store;
  final void Function(File, String) _moveFile;
  final ProjectRemote? _remoteOverride;
  ProjectRemote? _workspaceRemote;
  ProjectRemote get _remote =>
      _remoteOverride ??
      (_workspaceRemote ??= PterodactylProjectRemote(store.workspace));
  final MachineLinks? _machinesOverride;
  late final MachineLinks _machines =
      _machinesOverride ??
      MachineLinks(
        MachineStore(
          ManagerContext(rootDir: store.workspace, verbose: false).metadataDir,
        ),
      );
  static final Map<String, AsyncGate> _gates = <String, AsyncGate>{};
  static const String _manifestName = '.multiplexor-project-artifacts.json';
  static const Set<String> _platforms = <String>{
    'plugin',
    'fabric',
    'forge',
    'neoforge',
    'velocity',
    'bungee',
  };

  Future<Map<String, Object?>> configure(
    String name, {
    String? path,
    String? platform,
    String? minecraft,
    String? instance,
    bool dropins = false,
    String? machine,
    String? remoteServer,
    String? connection,
    String? remoteDirectory,
    bool restart = false,
    bool? auto,
  }) async {
    projectIdentifier(name);
    if ((path != null ? 1 : 0) +
            (instance != null ? 1 : 0) +
            (dropins ? 1 : 0) +
            (remoteServer != null ? 1 : 0) !=
        1) {
      throw const FormatException(
        'Choose one destination path, instance, dropins or remote server',
      );
    }
    if (remoteServer == null &&
        (connection != null || remoteDirectory != null || restart)) {
      throw const FormatException(
        'Connection, folder and restart apply only to remote destinations',
      );
    }
    if (machine != null && instance == null && !dropins) {
      throw const FormatException(
        'A machine applies only to instance and dropins destinations',
      );
    }
    if (platform != null && !_platforms.contains(platform)) {
      throw FormatException('Unknown destination platform: $platform');
    }
    if (minecraft != null) projectMinecraftVersion(minecraft);
    Map<String, Object?> destination = <String, Object?>{
      'name': name,
      'kind': instance != null
          ? 'instance'
          : dropins
          ? 'dropins'
          : remoteServer != null
          ? 'remote'
          : 'directory',
      if (path != null) 'path': _safePath(path),
      'platform': ?platform,
      'minecraft': ?minecraft,
      'instance': ?instance,
      if (machine != null) 'machine': _machines.store.require(machine).id,
      if (remoteServer != null)
        ...await _configureRemote(
          remoteServer,
          connection: connection,
          directory: remoteDirectory,
          restart: restart,
          platform: platform,
          minecraft: minecraft,
        ),
    };
    if (machine == null) {
      destination = await _resolve(destination, checkRuntime: false);
    } else {
      final Map<String, Object?> found = await _onMachine(
        destination,
        (MachineConnection connection) => connection.request(
          'delivery.resolve',
          <String, Object?>{'destination': destination},
        ),
      );
      for (final String key in const <String>[
        'path',
        'consumer',
        'platform',
        'minecraft',
      ]) {
        if (found[key] case final String value) destination[key] = value;
      }
    }
    return store.locked(() async {
      List<Map<String, Object?>> saved = destinations();
      destination['auto'] =
          auto ??
          projectDestinationAuto(
            saved
                    .where((Map<String, Object?> item) => item['name'] == name)
                    .firstOrNull ??
                const <String, Object?>{},
          );
      List<Map<String, Object?>> configured = saved
        ..removeWhere((Map<String, Object?> item) => item['name'] == name)
        ..add(destination)
        ..sort(
          (Map<String, Object?> a, Map<String, Object?> b) =>
              (a['name'] as String).compareTo(b['name'] as String),
        );
      _safePath(store.destinationsFile.path);
      projectAtomicJson(store.destinationsFile, <String, Object?>{
        'schema': 1,
        'destinations': configured,
      });
      return destination;
    });
  }

  /// The remote half of a destination: the server is resolved once here so
  /// deliveries upload by identifier without listing the panel again.
  Future<Map<String, Object?>> _configureRemote(
    String selector, {
    required String? connection,
    required String? directory,
    required bool restart,
    required String? platform,
    required String? minecraft,
  }) async {
    if (platform == null) {
      throw const FormatException(
        'Remote destinations need a platform: plugin, fabric, forge, '
        'neoforge, velocity or bungee',
      );
    }
    bool plugins = <String>{'plugin', 'velocity', 'bungee'}.contains(platform);
    if (minecraft == null && platform != 'velocity' && platform != 'bungee') {
      throw const FormatException(
        "Remote destinations need the server's Minecraft version, e.g. 26.3",
      );
    }
    String folder = directory ?? (plugins ? 'plugins' : 'mods');
    if (folder != 'plugins' && folder != 'mods') {
      throw const FormatException('Remote folder must be plugins or mods');
    }
    List<ProjectRemoteConnection> saved = _remote.connections();
    String? chosen = connection ?? _remote.activeConnection();
    if (saved.isEmpty || chosen == null) {
      throw const FormatException(projectNoRemoteConnection);
    }
    if (!saved.any((ProjectRemoteConnection item) => item.id == chosen)) {
      throw FormatException('Unknown Remote connection: $chosen');
    }
    ProjectRemoteServer server;
    try {
      server = await _remote.resolveServer(chosen, selector);
    } catch (error) {
      throw StateError(
        'Cannot find server $selector: ${projectRemoteFailure(error)}',
      );
    }
    return <String, Object?>{
      'connection': chosen,
      'server': server.identifier,
      'serverName': server.name,
      'directory': folder,
      'restart': restart,
    };
  }

  Future<Map<String, Object?>> remove(String name) async {
    projectIdentifier(name);
    return store.locked(() async {
      List<Map<String, Object?>> configured = destinations();
      int index = configured.indexWhere(
        (Map<String, Object?> item) => item['name'] == name,
      );
      if (index < 0) throw FormatException('Unknown destination: $name');
      Map<String, Object?> removed = configured.removeAt(index);
      _safePath(store.destinationsFile.path);
      projectAtomicJson(store.destinationsFile, <String, Object?>{
        'schema': 1,
        'destinations': configured,
      });
      return removed;
    });
  }

  /// Delivers the successful jars and resource packs of run [runId], or with
  /// no run the last good ones kept for each target, to [destination].
  /// [targets] narrows either to those `project:target` keys.
  Future<Map<String, Object?>> deploy(
    String? runId,
    String destination, {
    List<String>? targets,
    bool preview = false,
    bool automatic = false,
  }) async {
    if (runId != null) projectIdentifier(runId);
    Map<String, Object?> configured = destinations().firstWhere(
      (Map<String, Object?> item) => item['name'] == destination,
      orElse: () => throw FormatException('Unknown destination: $destination'),
    );
    if (automatic) {
      if (runId == null || targets == null || targets.length != 1) {
        throw const FormatException(
          'Automatic delivery requires a run and one target',
        );
      }
      if (!_selectAutomatic(runId, configured, targets.single)) {
        return <String, Object?>{
          'runId': runId,
          'destination': destination,
          'status': 'skipped',
          'reason': 'No compatible runtime artifacts',
          'actions': <Object?>[],
        };
      }
    }
    if (configured['kind'] == 'remote') {
      // The panel server identifier is independent of destination and
      // connection aliases. Share this lock with concurrent CLI deliveries.
      final server = configured['server'] as String;
      return _gates.putIfAbsent('remote:$server', AsyncGate.new).run(() async {
        if (preview) return _deployRemote(runId, configured, targets, true);
        final lockPath = p.join(
          store.directory.path,
          'deployment-locks',
          '${projectDigest(server)}.lock',
        );
        _regularFileOrMissing(lockPath);
        File(lockPath).parent.createSync(recursive: true);
        final lock = File(lockPath).openSync(mode: FileMode.append);
        try {
          await lock.lock(FileLock.blockingExclusive);
          return await _deployRemote(runId, configured, targets, false);
        } finally {
          lock.closeSync();
        }
      });
    }
    if (configured['machine'] != null) {
      return _deployToMachine(runId, configured, targets, preview);
    }
    return _deployHere(
      runId,
      configured,
      () => _select(
        _source(runId, targets),
        runId,
        configured,
        targets,
        runtime: configured['kind'] != 'directory',
      ),
      preview: preview,
    );
  }

  /// Installs [artifacts] another Multiplexor sent for a server or the
  /// dropins of this workspace.
  Future<Map<String, Object?>> receive(
    Map<String, Object?> destination,
    List<Map<String, Object?>> artifacts, {
    required bool preview,
  }) => _deployHere(
    null,
    destination,
    () async => (artifacts, const <Map<String, Object?>>[]),
    preview: preview,
  );

  /// What a destination for [receive] stands for in this workspace.
  Future<Map<String, Object?>> resolve(Map<String, Object?> destination) =>
      _resolve(destination, checkRuntime: false);

  Future<Map<String, Object?>> _deployToMachine(
    String? runId,
    Map<String, Object?> destination,
    List<String>? targets,
    bool preview,
  ) async {
    final _Selection chosen = await _select(
      _source(runId, targets),
      runId,
      destination,
      targets,
      runtime: true,
    );
    final Map<String, Object?> result = await _onMachine(destination, (
      MachineConnection connection,
    ) async {
      final List<Map<String, Object?>> artifacts = <Map<String, Object?>>[];
      for (final Map<String, Object?> artifact in chosen.$1) {
        artifacts.add(<String, Object?>{
          ...artifact,
          if (!preview)
            'source': await uploadToMachine(
              connection,
              File(artifact['source'] as String),
            ),
        });
      }
      return connection.request('delivery.install', <String, Object?>{
        'destination': destination,
        'artifacts': artifacts,
        'preview': preview,
      });
    });
    return <String, Object?>{
      ...result,
      'runId': runId,
      'machine': _machines.store.require(destination['machine'] as String).name,
      'skipped': chosen.$2,
    };
  }

  /// The `result` the machine of [destination] answers with, over a
  /// connection of its own: a build worker shares none with the dashboard.
  Future<Map<String, Object?>> _onMachine(
    Map<String, Object?> destination,
    Future<MachineFrame> Function(MachineConnection) ask,
  ) async {
    final Machine machine = _machines.store.require(
      destination['machine'] as String,
    );
    final MachineConnection connection = _machines.separate(machine);
    try {
      return (await ask(connection)).value<Map<String, Object?>>('result');
    } on MachineFailure catch (error) {
      throw StateError('${machine.name}: ${error.message}');
    } on MachineOffline catch (error) {
      throw StateError(
        error.message.contains(machine.name)
            ? error.message
            : '${machine.name}: ${error.message}',
      );
    } finally {
      await connection.close();
    }
  }

  Future<Map<String, Object?>> _deployHere(
    String? runId,
    Map<String, Object?> configured,
    Future<_Selection> Function() select, {
    required bool preview,
  }) async {
    Map<String, Object?> resolved = await _resolve(
      configured,
      checkRuntime: true,
    );
    String directory = resolved['path'] as String;
    return _gates.putIfAbsent(directory, AsyncGate.new).run(() async {
      _safePath(directory);
      if (preview) {
        return _prepare(runId, resolved, select, null, preview: true);
      }
      Directory(directory).createSync(recursive: true);
      String lockPath = p.join(directory, '$_manifestName.lock');
      _regularFileOrMissing(lockPath);
      RandomAccessFile lock = File(lockPath).openSync(mode: FileMode.append);
      Directory? stage;
      bool locked = false;
      bool preserveStage = false;
      try {
        await lock.lock(FileLock.blockingExclusive);
        locked = true;
        resolved = await _resolve(configured, checkRuntime: true);
        if (resolved['path'] != directory) {
          throw StateError('Destination changed while deployment was starting');
        }
        stage = Directory.systemTemp.createTempSync('multiplexor-stage-');
        return await _prepare(runId, resolved, select, stage, preview: false);
      } on _DeploymentRecoveryFailure {
        preserveStage = true;
        rethrow;
      } finally {
        try {
          if (stage != null && !preserveStage) {
            stage.deleteSync(recursive: true);
          }
        } finally {
          if (locked) lock.unlockSync();
          lock.closeSync();
        }
      }
    });
  }

  List<Map<String, Object?>> destinations() {
    _regularFileOrMissing(store.destinationsFile.path);
    if (!store.destinationsFile.existsSync()) return <Map<String, Object?>>[];
    Map<String, Object?> saved = projectReadJson(store.destinationsFile);
    if (saved['schema'] != 1 || saved['destinations'] is! List<Object?>) {
      throw const FormatException('Invalid project destinations');
    }
    return (saved['destinations'] as List<Object?>).map(projectObject).toList();
  }

  bool _selectAutomatic(
    String runId,
    Map<String, Object?> destination,
    String target,
  ) {
    File runFile = store.runFile(runId);
    _regularFileOrMissing(runFile.path);
    Map<String, Object?> run = projectReadJson(runFile);
    Map<String, Object?> job = (run['jobs'] as List<Object?>)
        .map(projectObject)
        .firstWhere((Map<String, Object?> item) => item['key'] == target);
    if (job['status'] != 'succeeded' ||
        !(job['artifacts'] as List<Object?>)
            .map(projectObject)
            .any(
              (Map<String, Object?> artifact) =>
                  projectArtifactMatches(destination, artifact),
            )) {
      return false;
    }
    if (destination['kind'] != 'directory') {
      Set<String> selected = projectStrings(run['targets']).toSet();
      for (Object? raw in run['projects'] as List<Object?>) {
        BuildProject project = BuildProject.fromJson(projectObject(raw));
        if (!target.startsWith('${project.id}:')) continue;
        for (ProjectTarget candidate in project.targets) {
          String key = '${project.id}:${candidate.id}';
          if (key != target &&
              selected.contains(key) &&
              candidate.artifacts.any(
                (ProjectArtifact artifact) =>
                    projectArtifactMatches(destination, artifact.toJson()),
              )) {
            throw StateError(
              'Multiple compatible targets for ${project.id}; deliver one project:target manually',
            );
          }
        }
      }
    }
    return true;
  }

  Future<Map<String, Object?>> _resolve(
    Map<String, Object?> configured, {
    required bool checkRuntime,
  }) async {
    Map<String, Object?> result = Map<String, Object?>.from(configured);
    String kind = result['kind'] as String;
    if (kind == 'directory') {
      String path = _safePath(result['path'] as String);
      FileSystemEntityType type = FileSystemEntity.typeSync(
        path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.directory &&
          type != FileSystemEntityType.notFound) {
        throw FileSystemException('Expected a deployment directory', path);
      }
      result['path'] = path;
      return result;
    }
    if (kind == 'remote') return result;
    if (kind != 'instance' && kind != 'dropins') {
      throw FormatException('Unknown destination kind: $kind');
    }
    String? platform = result['platform'] as String?;
    ConsumerProfile? consumer = ConsumerProfile.parse(
      result['consumer'] as String? ?? platform,
    );
    if (kind == 'instance' &&
        (platform == null || platform == 'velocity' || platform == 'bungee')) {
      consumer ??= ConsumerProfile.plugin;
    }
    if (consumer == null ||
        (kind == 'dropins' && !ConsumerProfile.names.contains(platform))) {
      throw const FormatException(
        'Dropins require a plugin, Fabric, Forge or NeoForge platform',
      );
    }
    ManagerContext context = ManagerContext(
      rootDir: store.workspace,
      verbose: false,
    );
    NativeCommandService commands = NativeCommandService(
      context: context,
      consumerService: ConsumerService(context),
    )..setConsumerOverride(consumer);
    try {
      if (kind == 'dropins') {
        String? minecraft = result['minecraft'] as String?;
        if (minecraft == null) {
          throw const FormatException(
            'Dropins require an exact Minecraft version',
          );
        }
        projectMinecraftVersion(minecraft);
        String directory = await _command(commands, <String>[
          consumer == ConsumerProfile.plugin ? 'plugins' : 'mods',
          'show-source',
        ]);
        result['path'] = _safePath(directory);
        result['consumer'] = consumer.shortName;
        return result;
      }
      String instance = result['instance'] as String;
      String directory = _safePath(
        await _command(commands, <String>['instance', 'path', instance]),
      );
      File source = File(p.join(directory, '.server-source'));
      _regularFileOrMissing(source.path);
      if (!source.existsSync()) {
        throw StateError('Instance has no server metadata: $instance');
      }
      Map<String, String> metadata = <String, String>{};
      for (String line in source.readAsLinesSync()) {
        int separator = line.indexOf('=');
        if (separator > 0) {
          metadata[line.substring(0, separator).trim()] = line
              .substring(separator + 1)
              .trim();
        }
      }
      String actualPlatform = switch (metadata['type']) {
        'paper' ||
        'purpur' ||
        'folia' ||
        'canvas' ||
        'leaf' ||
        'spigot' => 'plugin',
        'forge' || 'mohist' => 'forge',
        'fabric' => 'fabric',
        'neoforge' => 'neoforge',
        'velocity' => 'velocity',
        'bungee' => 'bungee',
        _ => throw StateError(
          'Instance has no supported server type: $instance',
        ),
      };
      if (platform != null && platform != actualPlatform) {
        throw StateError(
          'Instance $instance uses $actualPlatform, not $platform',
        );
      }
      String? actualMinecraft = metadata['mc'];
      if (actualPlatform != 'velocity' && actualPlatform != 'bungee') {
        if (actualMinecraft == null) {
          throw StateError('Instance has no Minecraft version: $instance');
        }
        projectMinecraftVersion(actualMinecraft);
      }
      String? requestedMinecraft = result['minecraft'] as String?;
      if (requestedMinecraft != null && requestedMinecraft != actualMinecraft) {
        throw StateError('Instance Minecraft version changed: $instance');
      }
      if (checkRuntime) {
        if (metadata['locked']?.toLowerCase() == 'true') {
          throw StateError('Instance is locked: $instance');
        }
        String states = await _command(commands, <String>['runtime', 'states']);
        List<List<String>> rows = states
            .split('\n')
            .map((String line) => line.split('\t'))
            .where((List<String> row) => row.first == instance)
            .toList();
        if (rows.length != 1 ||
            rows.first.length < 5 ||
            rows.first[1] != 'stopped' ||
            rows.first[4] == 'locked') {
          throw StateError('Instance must be stopped and unlocked: $instance');
        }
      }
      result['path'] = _safePath(
        p.join(
          directory,
          <String>{'plugin', 'velocity', 'bungee'}.contains(actualPlatform)
              ? 'plugins'
              : 'mods',
        ),
      );
      result['consumer'] = consumer.shortName;
      result['platform'] = actualPlatform;
      if (actualMinecraft != null) result['minecraft'] = actualMinecraft;
      return result;
    } finally {
      commands.disposeRcon();
    }
  }

  /// The run [runId], or with none a run of the last good jars kept for
  /// [targets] (every catalog target when null) from each project's selected
  /// source.
  Map<String, Object?> _source(String? runId, List<String>? targets) {
    if (runId != null) {
      File runFile = store.runFile(runId);
      _regularFileOrMissing(runFile.path);
      if (!runFile.existsSync()) {
        throw FormatException('Unknown build run: $runId');
      }
      return projectReadJson(runFile);
    }
    List<String> keys =
        targets ??
        <String>[
          for (BuildProject project in store.projects())
            for (ProjectTarget target in project.targets)
              '${project.id}:${target.id}',
        ];
    List<Map<String, Object?>> jobs = <Map<String, Object?>>[];
    for (String key in keys) {
      List<String> parts = key.split(':');
      if (parts.length != 2) {
        throw FormatException('Expected project:target: $key');
      }
      Map<String, Object?>? record = store.retainedRecord(
        projectIdentifier(parts.first),
        projectIdentifier(parts.last),
        source: store.selectedSourceKey(parts.first),
      );
      if (record == null) continue;
      jobs.add(<String, Object?>{
        'key': key,
        'status': 'succeeded',
        'runId': record['runId'],
        'source': record['source'],
        'artifacts': record['artifacts'],
      });
    }
    if (jobs.isEmpty) {
      throw StateError(
        targets == null
            ? 'No target has a successful build to deliver'
            : 'No successful build is kept for ${keys.join(', ')}',
      );
    }
    return <String, Object?>{'jobs': jobs};
  }

  /// The successful runtime artifacts of [run] that [destination] accepts,
  /// each verified against the kept build output and carrying its `source`
  /// path and owning `runId`, plus the incompatible ones as skipped.
  Future<_Selection> _select(
    Map<String, Object?> run,
    String? runId,
    Map<String, Object?> destination,
    List<String>? targets, {
    required bool runtime,
  }) async {
    List<Map<String, Object?>> selected = <Map<String, Object?>>[];
    List<Map<String, Object?>> skipped = <Map<String, Object?>>[];
    Set<String> projects = <String>{};
    for (Object? rawJob in run['jobs'] as List<Object?>) {
      Map<String, Object?> job = projectObject(rawJob);
      if (targets != null && !targets.contains(job['key'])) continue;
      if (job['status'] != 'succeeded') continue;
      for (Object? raw in job['artifacts'] as List<Object?>? ?? <Object?>[]) {
        Map<String, Object?> artifact = projectObject(raw);
        if (artifact['role'] != 'runtime') continue;
        if (!projectArtifactMatches(destination, artifact)) {
          skipped.add(<String, Object?>{
            'target': job['key'],
            'file': artifact['file'],
            'reason': 'incompatible',
          });
          continue;
        }
        String project = projectIdentifier(artifact['project']);
        String target = projectIdentifier(artifact['target']);
        String source = _safePath(artifact['file'] as String);
        Object? built = artifact['buildSource'];
        Object? key = built is Map<String, Object?> ? built['key'] : null;
        if (!p.isWithin(
          p.normalize(
            p.absolute(
              store
                  .artifactDirectory(
                    project,
                    target,
                    source: key is String ? key : '',
                  )
                  .path,
            ),
          ),
          source,
        )) {
          throw FileSystemException(
            'Artifact is outside the retained build outputs',
            source,
          );
        }
        _regularFileOrMissing(source);
        File file = File(source);
        if (!file.existsSync() ||
            file.lengthSync() != artifact['size'] ||
            await projectFileHash(file) != _hash(artifact['sha256'])) {
          throw StateError(
            runId == null
                ? 'A newer build of ${job['key']} replaced its kept files; deliver again'
                : 'A newer build of ${job['key']} replaced the artifacts of $runId; deploy the newer run',
          );
        }
        if (runtime && !projects.add(project)) {
          throw StateError(
            'Multiple compatible targets for $project; choose one project:target',
          );
        }
        selected.add(<String, Object?>{
          ...artifact,
          'file': p.basename(source),
          'source': source,
          'runId': job['runId'] ?? runId,
        });
      }
    }
    if (selected.isEmpty) {
      throw StateError('No successful compatible runtime artifacts selected');
    }
    return (selected, skipped);
  }

  Future<Map<String, Object?>> _deployRemote(
    String? runId,
    Map<String, Object?> destination,
    List<String>? targets,
    bool preview,
  ) async {
    final _Selection chosen = await _select(
      _source(runId, targets),
      runId,
      destination,
      targets,
      runtime: true,
    );
    String server = destination['server'] as String;
    String serverName = destination['serverName'] as String? ?? server;
    String directory = '/${destination['directory'] ?? 'plugins'}';
    Map<String, Object?> result = <String, Object?>{
      'runId': runId,
      'destination': destination['name'],
      'kind': 'remote',
      'preview': preview,
      'server': serverName,
      'directory': directory,
      'actions': <Map<String, Object?>>[
        for (Map<String, Object?> artifact in chosen.$1)
          <String, Object?>{
            'action': 'upload',
            'file': artifact['file'],
            'project': artifact['project'],
            'target': artifact['target'],
            'source': ?artifact['buildSource'],
            'untested': ?artifact['untested'],
          },
      ],
      if (_untested(chosen.$1)) 'untested': true,
      'skipped': chosen.$2,
    };
    if (preview) return result;
    PterodactylUploadResult uploaded;
    try {
      uploaded = await _remote.upload(
        connection: destination['connection'] as String,
        server: server,
        jars: <File>[
          for (Map<String, Object?> artifact in chosen.$1)
            File(artifact['source'] as String),
        ],
        directory: directory,
        restart: destination['restart'] == true,
      );
    } catch (error) {
      throw StateError(
        'Upload to $serverName failed: ${projectRemoteFailure(error)}',
      );
    }
    return <String, Object?>{
      ...result,
      'uploaded': uploaded.uploaded,
      'replaced': uploaded.replaced,
      'restarted': uploaded.restarted,
    };
  }

  Future<Map<String, Object?>> _prepare(
    String? runId,
    Map<String, Object?> destination,
    Future<_Selection> Function() select,
    Directory? stage, {
    required bool preview,
  }) async {
    String directory = destination['path'] as String;
    bool runtime = destination['kind'] != 'directory';
    File manifest = File(p.join(directory, _manifestName));
    _regularFileOrMissing(manifest.path);
    String? originalManifest = manifest.existsSync()
        ? manifest.readAsStringSync()
        : null;
    List<Map<String, Object?>> previous = _readManifest(manifest);
    final _Selection chosen = await select();
    List<Map<String, Object?>> skipped = chosen.$2;
    List<Map<String, Object?>> selected = <Map<String, Object?>>[];
    Set<String> filenames = <String>{};
    for (Map<String, Object?> artifact in chosen.$1) {
      String filename = artifact['file'] as String;
      if (destination['kind'] == 'dropins') {
        filename =
            previous
                    .where(
                      (Map<String, Object?> entry) =>
                          entry['project'] == artifact['project'],
                    )
                    .firstOrNull?['file']
                as String? ??
            '${artifact['project']}.jar';
      }
      filename = _filename(filename, artifact['type']);
      if (!filenames.add(filename.toLowerCase())) {
        throw StateError('Deployment filename collision: $filename');
      }
      selected.add(<String, Object?>{...artifact, 'file': filename});
    }
    Map<String, Map<String, Object?>> owned = <String, Map<String, Object?>>{
      for (Map<String, Object?> entry in previous)
        (entry['file'] as String).toLowerCase(): entry,
    };
    Set<String> replacing = selected
        .map((Map<String, Object?> entry) => _identity(entry, runtime))
        .toSet();
    List<Map<String, Object?>> retained = previous
        .where(
          (Map<String, Object?> entry) =>
              !replacing.contains(_identity(entry, runtime)),
        )
        .toList();
    List<Map<String, Object?>> affected = previous
        .where(
          (Map<String, Object?> entry) =>
              replacing.contains(_identity(entry, runtime)),
        )
        .toList();
    // Build output folders are overwritten even when a jar was edited by
    // hand; a server instance keeps the guard.
    bool overwrite =
        destination['kind'] == 'directory' || destination['kind'] == 'dropins';
    Set<String> edited = <String>{};
    for (Map<String, Object?> entry in affected) {
      if (await _editedOwned(directory, entry, allow: overwrite)) {
        edited.add((entry['file'] as String).toLowerCase());
      }
    }
    for (Map<String, Object?> artifact in selected) {
      String filename = artifact['file'] as String;
      String path = p.join(directory, filename);
      _regularFileOrMissing(path);
      Map<String, Object?>? prior = owned[filename.toLowerCase()];
      if (prior != null && !replacing.contains(_identity(prior, runtime))) {
        throw StateError(
          'Artifact belongs to another managed target: $filename',
        );
      }
      if (File(path).existsSync() && prior == null) {
        throw StateError(
          'Deployment would overwrite an unmanaged file: $filename',
        );
      }
    }
    List<Map<String, Object?>> actions = <Map<String, Object?>>[
      for (Map<String, Object?> entry in affected)
        if (!filenames.contains((entry['file'] as String).toLowerCase()) &&
            File(p.join(directory, entry['file'] as String)).existsSync())
          <String, Object?>{'action': 'remove', 'file': entry['file']},
      for (Map<String, Object?> entry in selected)
        <String, Object?>{
          'action':
              File(p.join(directory, entry['file'] as String)).existsSync()
              ? 'replace'
              : 'install',
          'file': entry['file'],
          if (edited.contains((entry['file'] as String).toLowerCase()))
            'edited': true,
          'project': entry['project'],
          'target': entry['target'],
          'sha256': entry['sha256'],
          'source': ?entry['buildSource'],
          'untested': ?entry['untested'],
        },
    ];
    if (!preview) {
      List<Map<String, Object?>> next = <Map<String, Object?>>[...retained];
      Map<File, String> prepared = <File, String>{};
      for (Map<String, Object?> artifact in selected) {
        File staged = File(p.join(stage!.path, 'new-${prepared.length}'));
        await File(artifact['source'] as String).copy(staged.path);
        if (await projectFileHash(staged) != artifact['sha256']) {
          throw StateError(
            'Build artifact changed while staging: ${artifact['source']}',
          );
        }
        prepared[staged] = p.join(directory, artifact['file'] as String);
        next.add(<String, Object?>{
          for (String key in <String>[
            'file',
            'sha256',
            'size',
            'project',
            'target',
          ])
            key: artifact[key],
          'type': ?artifact['type'],
          'runId': artifact['runId'],
          'untested': ?artifact['untested'],
        });
      }
      File pending = File(p.join(stage!.path, 'manifest.json'));
      pending.writeAsStringSync(
        jsonEncode(<String, Object?>{'schema': 1, 'artifacts': next}),
        flush: true,
      );
      Map<String, Object?> currentDestination = await _resolve(
        destination,
        checkRuntime: true,
      );
      if (currentDestination['path'] != directory) {
        throw StateError('Destination changed while artifacts were staged');
      }
      for (Map<String, Object?> entry in affected) {
        await _editedOwned(directory, entry, allow: overwrite);
      }
      _regularFileOrMissing(manifest.path);
      if ((manifest.existsSync() ? manifest.readAsStringSync() : null) !=
          originalManifest) {
        throw StateError(
          'Deployment ownership changed while artifacts were staged',
        );
      }
      for (String path in prepared.values) {
        _regularFileOrMissing(path);
        if (File(path).existsSync() &&
            !owned.containsKey(p.basename(path).toLowerCase())) {
          throw StateError(
            'Deployment would overwrite an unmanaged file: $path',
          );
        }
      }
      _commit(manifest, pending, prepared, affected, stage);
      for (Map<String, Object?> artifact in selected) {
        File placed = File(p.join(directory, artifact['file'] as String));
        if (!placed.existsSync() || placed.lengthSync() != artifact['size']) {
          throw StateError(
            'Delivered file is missing afterwards: ${placed.path}',
          );
        }
      }
    }
    return <String, Object?>{
      'runId': runId,
      'destination': destination['name'],
      'preview': preview,
      'path': directory,
      'actions': actions,
      if (_untested(selected)) 'untested': true,
      'skipped': skipped,
    };
  }

  bool _untested(List<Map<String, Object?>> artifacts) => artifacts.any(
    (Map<String, Object?> artifact) => artifact['untested'] == true,
  );

  List<Map<String, Object?>> _readManifest(File manifest) {
    if (!manifest.existsSync()) return <Map<String, Object?>>[];
    Map<String, Object?> saved = projectReadJson(manifest);
    if (saved['schema'] != 1 || saved['artifacts'] is! List<Object?>) {
      throw const FormatException('Invalid deployment ownership manifest');
    }
    Set<String> names = <String>{};
    List<Map<String, Object?>> entries = (saved['artifacts'] as List<Object?>)
        .map(projectObject)
        .toList();
    for (Map<String, Object?> entry in entries) {
      if (!names.add(
        _filename(entry['file'] as String, entry['type']).toLowerCase(),
      )) {
        throw const FormatException('Duplicate deployment ownership filename');
      }
      projectIdentifier(entry['project']);
      projectIdentifier(entry['target']);
      _hash(entry['sha256']);
    }
    return entries;
  }

  /// Whether a managed jar was changed by something else since its delivery.
  /// Unless [allow]ed, such a jar stops the delivery.
  Future<bool> _editedOwned(
    String directory,
    Map<String, Object?> entry, {
    required bool allow,
  }) async {
    String path = p.join(directory, entry['file'] as String);
    _regularFileOrMissing(path);
    File file = File(path);
    if (!file.existsSync() || await projectFileHash(file) == entry['sha256']) {
      return false;
    }
    if (!allow) {
      throw StateError('Managed artifact changed outside Multiplexor: $path');
    }
    return true;
  }

  void _commit(
    File manifest,
    File pending,
    Map<File, String> prepared,
    List<Map<String, Object?>> affected,
    Directory stage,
  ) {
    Map<String, String> backups = <String, String>{};
    Set<String> installed = <String>{};
    try {
      Set<String> replacing = <String>{
        for (Map<String, Object?> entry in affected)
          p.join(manifest.parent.path, entry['file'] as String),
        ...prepared.values,
        manifest.path,
      };
      for (String path in replacing) {
        _regularFileOrMissing(path);
        if (File(path).existsSync()) {
          String backup = p.join(stage.path, 'backup-${backups.length}');
          _moveFile(File(path), backup);
          backups[path] = backup;
        }
      }
      for (MapEntry<File, String> artifact in prepared.entries) {
        _moveFile(artifact.key, artifact.value);
        installed.add(artifact.value);
      }
      _moveFile(pending, manifest.path);
      installed.add(manifest.path);
    } catch (error) {
      try {
        for (String path in installed) {
          File(path).deleteSync();
        }
        for (MapEntry<String, String> backup in backups.entries) {
          _moveFile(File(backup.value), backup.key);
        }
      } catch (recoveryError) {
        throw _DeploymentRecoveryFailure(
          'Deployment failed: $error. Recovery failed: $recoveryError. Backups: ${stage.path}',
        );
      }
      rethrow;
    }
  }

  static Future<String> _command(
    NativeCommandService commands,
    List<String> arguments,
  ) async {
    CapturedResult result = await commands.execute(arguments, stream: false);
    if (!result.success) throw StateError(result.stderr.trim());
    return result.stdout.trim();
  }

  static String _identity(Map<String, Object?> entry, bool runtime) => runtime
      ? entry['project'] as String
      : '${entry['project']}:${entry['target']}';

  /// [name] when it is a bare file name with the extension of an artifact
  /// [type]: `.zip` for a resource pack, `.jar` otherwise.
  static String _filename(String name, Object? type) {
    bool pack = type == 'resourcepack';
    if (name.isEmpty ||
        p.basename(name) != name ||
        name.contains('\\') ||
        name.contains('\u0000') ||
        !name.toLowerCase().endsWith(pack ? '.zip' : '.jar')) {
      throw FormatException(
        'Invalid deployment ${pack ? 'resource pack' : 'jar'} filename: $name',
      );
    }
    return name;
  }

  static String _hash(Object? value) {
    if (value is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(value)) {
      throw const FormatException('Invalid artifact SHA-256');
    }
    return value;
  }

  static String _safePath(String path) {
    if (path.trim().isEmpty || path.contains('\u0000')) {
      throw const FormatException('Deployment path must not be empty');
    }
    String absolute = p.normalize(p.absolute(path));
    String current = absolute;
    while (true) {
      FileSystemEntityType type = FileSystemEntity.typeSync(
        current,
        followLinks: false,
      );
      if (type == FileSystemEntityType.link) {
        throw FileSystemException(
          'Deployment paths cannot contain symbolic links',
          current,
        );
      }
      if (current != absolute &&
          type != FileSystemEntityType.directory &&
          type != FileSystemEntityType.notFound) {
        throw FileSystemException(
          'Deployment path parent is not a directory',
          current,
        );
      }
      String parent = p.dirname(current);
      if (parent == current) return absolute;
      current = parent;
    }
  }

  static void _regularFileOrMissing(String path) {
    _safePath(path);
    FileSystemEntityType type = FileSystemEntity.typeSync(
      path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.file &&
        type != FileSystemEntityType.notFound) {
      throw FileSystemException('Expected a regular deployment file', path);
    }
  }
}

class _DeploymentRecoveryFailure implements Exception {
  _DeploymentRecoveryFailure(this.message);
  final String message;
  @override
  String toString() => message;
}
