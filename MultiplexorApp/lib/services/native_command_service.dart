import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:multiplexor/cli/command_help.dart';
import 'package:multiplexor/cli/local_command.dart';
import 'package:path/path.dart' as p;

import '../models/build_cache.dart';
import '../models/build_version_catalog.dart';
import '../models/consumer_profile.dart';
import '../models/neoforge_version.dart';
import '../models/gameplay_swarm.dart';
import '../models/gameplay_sessions.dart';
import '../models/server_minecraft_version.dart';
import '../models/server_type.dart';
import '../models/upstream_release_branches.dart';
import '../utils/async_work_pool.dart';
import '../utils/delete_path.dart';
import '../utils/detached_process.dart';
import '../utils/duration_format.dart';
import '../utils/long_path.dart';
import '../utils/process_runner.dart';
import '../utils/table.dart';
import '../utils/terminal/ansi.dart';
import '../utils/windows_process_stats.dart';
import 'addons/addon_catalog.dart';
import 'addons/addon_installer.dart';
import 'addons/addon_resolver.dart';
import 'content/content_store.dart';
import '../utils/prompt/line_editor.dart';
import '../utils/prompt/line_input.dart';
import '../utils/prompt/menu.dart' show PromptBackNavigation;
import '../utils/terminal/term_io.dart';
import 'consumer_service.dart';
import 'build_process.dart';
import 'dropin_sync_policy.dart';
import 'gameplay_test_service.dart';
import 'instance_bulk.dart';
import 'java_runtime.dart';
import 'machines/copy_manifest.dart';
import 'manager_context.dart';
import 'minimal_log4j_config.dart';
import 'monitor/metric_sample.dart';
import 'native_console_terminal.dart';
import 'network_operation_lock.dart';
import 'networks/network_configuration.dart';
import 'networks/network_definition.dart';
import 'networks/network_store.dart';
import 'networks/velocity_download.dart';
import 'rcon_client.dart';
import 'projects/project_build_service.dart';
import 'recovery_snapshot.dart';
import 'recovery_runtime.dart';
import '../models/backup_summary.dart';
import 'runtime_input.dart';
import 'runtime_state.dart';
import 'runtime_stop.dart';
import 'server_ping.dart';
import 'storage_settings.dart';
import 'server_commands.dart';
import 'self_update_service.dart';
import 'self_update_release.dart';
import 'self_update_settings.dart';

part 'native_command_help.dart';
part 'native_cli_output.dart';
part 'native_command_addons.dart';
part 'native_command_updates.dart';
part 'native_command_bulk.dart';
part 'native_command_console.dart';
part 'native_command_copy.dart';
part 'native_command_recovery.dart';
part 'native_command_network.dart';
part 'native_command_swarm.dart';
part 'native_command_sessions.dart';

class NativeCommandService {
  NativeCommandService({
    required this.context,
    required this.consumerService,
    ProcessRunner processRunner = const ProcessRunner(),
    RecoveryRuntime? recoveryRuntime,
    Future<ProcessResult> Function(String, List<String>)? processExecutor,
    Future<int> Function(String)? javaInspector,
    Future<bool> Function(int)? portInUse,
    Future<void> Function(String)? resetBackupDeleter,
    this.contentResolverFactory,
    this.gameplayHarnessFactory,
    this.sessionHostLauncher,
  }) : _recoveryRuntimeOverride = recoveryRuntime,
       _processRunner = processRunner,
       _processExecutor = processExecutor,
       _portInUse = portInUse,
       _resetBackupDeleter = resetBackupDeleter ?? deletePath,
       _javaInspector = javaInspector ?? inspectJavaRuntime;

  final RecoveryRuntime? _recoveryRuntimeOverride;
  final AddonResolver Function(String)? contentResolverFactory;
  final GameplayTestService Function(ManagerContext)? gameplayHarnessFactory;
  final Future<int> Function(List<String>)? sessionHostLauncher;
  final ManagerContext context;
  final ConsumerService consumerService;
  final ProcessRunner _processRunner;
  final Future<int> Function(String) _javaInspector;
  final Future<bool> Function(int)? _portInUse;
  final Future<void> Function(String) _resetBackupDeleter;
  final Future<ProcessResult> Function(String, List<String>)? _processExecutor;
  static final AsyncGate _runtimePortGate = AsyncGate();
  static final Set<int> _reservedRuntimePorts = <int>{};
  static final Map<String, Future<void>> _startingWatchers =
      <String, Future<void>>{};
  static const Duration _tmuxSnapshotTtl = Duration(milliseconds: 500);
  Future<_TmuxSnapshot>? _tmuxSnapshot;
  DateTime _tmuxSnapshotAt = DateTime.fromMillisecondsSinceEpoch(0);
  ConsumerProfile? _consumerOverride;

  /// Persistent RCON connections, reused across dashboard refreshes so the
  /// server log isn't flooded with connect/disconnect lines every tick.
  final RconConnectionPool _rconPool = RconConnectionPool();

  /// Closes every pooled RCON connection. Call on shutdown.
  void disposeRcon() => _rconPool.disposeAll();

  List<BackupSummary> listBackups(String instance) =>
      _backupEntries(
            _activeConsumer,
            instance: _validateSimpleName(instance, label: 'instance'),
          )
          .map((_BackupEntry entry) {
            final Map<String, dynamic> manifest = entry.manifest;
            return BackupSummary(
              id: entry.id,
              label: manifest['label']?.toString() ?? '',
              createdAt: DateTime.parse(manifest['created_at'] as String),
            );
          })
          .toList(growable: false);

  void setConsumerOverride(ConsumerProfile? profile) {
    _consumerOverride = profile;
  }

  Map<int, List<String>> configuredInstancePorts() {
    final Map<int, List<String>> ports = <int, List<String>>{};
    for (final ConsumerProfile profile in ConsumerProfile.values) {
      for (final String instance in _instanceNames(profile)) {
        ports
            .putIfAbsent(
              _instanceGetServerPort(profile, instance),
              () => <String>[],
            )
            .add('${profile.shortName}/$instance');
      }
    }
    return ports;
  }

  Future<int> availableInstancePort(String instance) =>
      _findAvailableServerPort(_activeConsumer, instance);

  Future<CapturedResult> execute(
    List<String> args, {
    required bool stream,
  }) async {
    final io = _NativeIoBuffer(stream: stream);

    try {
      if (args.isEmpty) {
        _printHelp(io);
        return io.result(0);
      }

      final LocalCommand command = LocalCommand.parse(args);
      final exitCode = await _dispatch(command.arguments, io);
      return io.result(exitCode);
    } on FormatException catch (e) {
      io.error('[ERROR] ${e.message}');
      return io.result(2);
    } on _NativeCommandException catch (e) {
      io.error('[ERROR] ${e.message}');
      return io.result(e.exitCode);
    } catch (e, st) {
      io.error('[ERROR] $e');
      if (context.verbose) {
        io.error('$st');
      }
      return io.result(1);
    }
  }

  /// Creates the isolated blank instance used by Remote Pull while attaching
  /// a caller-owned marker during allocation. This intentionally bypasses the
  /// public command parser so the ownership token never becomes CLI surface.
  Future<CapturedResult> createIsolatedTransferInstance(
    String name, {
    required String creationToken,
  }) async {
    final _NativeIoBuffer io = _NativeIoBuffer(stream: false);
    try {
      _instanceCreateBlank(
        _activeConsumer,
        name,
        isolated: true,
        creationToken: creationToken,
        io: io,
      );
      return io.result(0);
    } on _NativeCommandException catch (error) {
      io.error('[ERROR] ${error.message}');
      return io.result(error.exitCode);
    } catch (error, stackTrace) {
      io.error('[ERROR] $error');
      if (context.verbose) io.error('$stackTrace');
      return io.result(1);
    }
  }

  /// Removes only a failed transfer allocation carrying the exact caller
  /// token. Existing or replaced filesystem entities are never removed.
  bool cleanupPartialTransferInstance(
    String name, {
    required String creationToken,
  }) => _deleteOwnedPartialInstance(
    _instanceDir(_activeConsumer, name),
    creationToken,
  );

  Future<int> _dispatch(List<String> args, _NativeIoBuffer io) async {
    if (args.length > 1 &&
        args.first == 'gameplay' &&
        const <String>{'sessions', 'sessions-host'}.contains(args[1])) {
      return _dispatchUnlocked(args, io);
    }
    if (args.isNotEmpty &&
        (const <String>{
              'instance',
              'server',
              'config',
              'backup',
              'addons',
              'gameplay',
              'content',
            }.contains(args.first) ||
            args.first == 'runtime' &&
                args.length > 1 &&
                args[1] == 'settings' ||
            args.first == 'plugins' &&
                args.length > 1 &&
                const <String>{
                  'sync',
                  'copy',
                  'iris-packs-link',
                }.contains(args[1]))) {
      return _withNetworkRuntimeStart(() => _dispatchUnlocked(args, io));
    }
    return _dispatchUnlocked(args, io);
  }

  Future<int> _dispatchUnlocked(List<String> args, _NativeIoBuffer io) async {
    if (isCliHelpRequest(args)) {
      return _printHelpForArgs(args, io);
    }
    if (isCliVersionRequest(args)) {
      _printVersion(io);
      return 0;
    }

    final command = args.first;
    final rest = args.sublist(1);

    switch (command) {
      case 'help':
      case '-h':
      case '--help':
        return _printHelpForArgs(args, io);
      case 'version':
        _printVersion(io);
        return 0;
      case 'doctor':
        return _dispatchDoctor(rest, io);
      case 'backup':
        return _dispatchBackup(rest, io);
      case 'content':
        return _dispatchContent(rest, io);
      case 'addons':
        return _dispatchAddons(rest, io);
      case 'updates':
        return rest.firstOrNull == 'apply' || rest.firstOrNull == 'discard'
            ? _withNetworkOperation(() => _dispatchUpdates(rest, io))
            : _dispatchUpdates(rest, io);
      case 'gameplay':
        return _dispatchGameplay(rest, io);
      case 'consumer':
        return _dispatchConsumer(rest, io);
      case 'instance':
        return _dispatchInstance(rest, io);
      case 'server':
        return _dispatchServer(rest, io);
      case 'runtime':
        return _dispatchRuntime(rest, io);
      case 'network':
        return _dispatchNetwork(rest, io);
      case 'plugins':
        return _dispatchPlugins(rest, io, mods: false);
      case 'mods':
        return _dispatchPlugins(rest, io, mods: true);
      case 'config':
        return _dispatchConfig(rest, io);
      case 'build':
        return _dispatchBuild(rest, io);
      case 'projects':
        return ProjectBuildService(
          rootDirectory: context.rootDir,
        ).command(rest, output: io.write, error: io.error);
      case 'storage':
        return _dispatchStorage(rest, io);
      default:
        throw _NativeCommandException('Unknown command: $command', 2);
    }
  }

  Future<int> _dispatchConsumer(List<String> args, _NativeIoBuffer io) async {
    final sub = args.isEmpty ? 'show' : args.first;
    final rest = args.isEmpty ? const <String>[] : args.sublist(1);

    switch (sub) {
      case 'list':
        final active = _activeConsumer;
        for (final profile in ConsumerProfile.values) {
          final mark = profile == active ? ' (active)' : '';
          io.write('${profile.shortName}$mark');
        }
        return 0;
      case 'show':
      case 'current':
        io.write(_activeConsumer.shortName);
        return 0;
      case 'use':
      case 'set':
        final raw = rest.isNotEmpty ? rest.first : '';
        final profile = ConsumerProfile.parse(raw);
        if (profile == null) {
          throw _NativeCommandException(
            'Usage: consumer use <plugin|forge|fabric|neoforge>',
            2,
          );
        }
        consumerService.ensureConsumerDirs(profile);
        consumerService.writeActive(profile);
        io.write('[OK] Active consumer: ${profile.shortName}');
        io.write('[INFO] Consumer root: ${_consumerRoot(profile)}');
        return 0;
      case 'path':
      case 'root':
        io.write(_consumerRoot(_activeConsumer));
        return 0;
      default:
        throw _NativeCommandException(
          'Usage: consumer <list|show|use|path>',
          2,
        );
    }
  }

  Future<int> _dispatchInstance(List<String> args, _NativeIoBuffer io) async {
    final sub = args.isEmpty ? 'list' : args.first;
    final rest = args.isEmpty ? const <String>[] : args.sublist(1);
    final profile = _activeConsumer;

    switch (sub) {
      case 'list':
        final active = _currentInstance(profile);
        for (final name in _instanceNames(profile)) {
          io.write(name == active ? '$name (active)' : name);
        }
        return 0;
      case 'bulk':
        return _dispatchInstanceBulk(profile, rest, io);
      case 'current':
        final current = _currentInstance(profile);
        if (current == null || current.isEmpty) {
          return 1;
        }
        io.write(current);
        return 0;
      case 'create':
        final name = _requireValue(
          rest,
          'Usage: instance create <name> [--isolated]',
        );
        final Map<String, String> options = _parseOptions(rest.sublist(1));
        if (options.keys.any((String key) => key != 'isolated')) {
          throw _NativeCommandException(
            'Usage: instance create <name> [--isolated]',
            2,
          );
        }
        final bool isolated = options['isolated'] == 'true';
        _instanceCreateBlank(profile, name, isolated: isolated, io: io);
        io.write(
          '[OK] Instance created: $name (port ${_instanceGetServerPort(profile, name)}${isolated ? ', isolated' : ''})',
        );
        return 0;
      case 'clone':
        if (rest.length < 2) {
          throw _NativeCommandException(
            'Usage: instance clone <source> <new>',
            2,
          );
        }
        await _instanceClone(profile, rest[0], rest[1], io: io);
        io.write(
          '[OK] Cloned instance: ${rest[0]} -> ${rest[1]} (port ${_instanceGetServerPort(profile, rest[1])})',
        );
        return 0;
      case 'delete':
        final name = _requireValue(rest, 'Usage: instance delete <name>');
        await _instanceDelete(profile, name, io: io);
        io.write('[OK] Deleted instance: $name');
        return 0;
      case 'reset':
        final name = _requireValue(rest, 'Usage: instance reset <name>');
        await _instanceReset(profile, name, io);
        io.write('[OK] Reset instance: $name');
        return 0;
      case 'activate':
        final name = _requireValue(rest, 'Usage: instance activate <name>');
        _instanceActivate(profile, name);
        io.write('[OK] Active instance: $name');
        return 0;
      case 'path':
        final name = rest.isNotEmpty ? rest.first : _currentInstance(profile);
        if (name == null || name.isEmpty) {
          throw _NativeCommandException('No active instance set', 2);
        }
        if (!_instanceExists(profile, name)) {
          throw _NativeCommandException('Instance not found: $name', 2);
        }
        io.write(_instanceDir(profile, name));
        return 0;
      case 'open':
        return _dispatchInstanceOpen(profile, rest, io);
      case 'safe-update':
        return _dispatchInstanceSafeUpdate(profile, rest, io);
      case 'update':
        return _dispatchInstanceUpdate(profile, rest, io);
      case 'isolated':
        return _dispatchInstanceIsolated(profile, rest, io);
      case 'lock':
        return _dispatchInstanceLock(profile, rest, io);
      case 'unlock':
        return _dispatchInstanceUnlock(profile, rest, io);
      case 'locked':
        return _dispatchInstanceLocked(profile, rest, io);
      case 'port':
        return _dispatchInstancePort(profile, rest, io);
      case 'motd-style':
        _instanceStyleMotd(profile, rest.isEmpty ? null : rest.first);
        io.write('[OK] Styled MOTD updated');
        return 0;
      case 'delete-all':
        return _dispatchInstanceDeleteAll(profile, rest, io);
      default:
        throw _NativeCommandException(
          'Usage: instance <list|bulk|create|clone|delete|reset|activate|path|open|update|safe-update|isolated|lock|unlock|locked|port|motd-style|current|delete-all>',
          2,
        );
    }
  }

  Future<int> _dispatchGameplay(List<String> args, _NativeIoBuffer io) async {
    final String sub = args.isEmpty ? 'doctor' : args.first;
    final List<String> rest = args.isEmpty ? const <String>[] : args.sublist(1);
    final GameplayTestService harness =
        gameplayHarnessFactory?.call(context) ??
        GameplayTestService(context: context);

    switch (sub) {
      case 'setup':
        return harness.setup(write: io.write, error: io.error);
      case 'doctor':
        final _FlexibleArgs parsed = _parseFlexibleArgs(
          rest,
          booleanFlags: const <String>{'json'},
        );
        return harness.doctor(
          json: parsed.flag('json'),
          version: parsed.option('version'),
          write: io.write,
          error: io.error,
        );
      case 'list':
        final _FlexibleArgs parsed = _parseFlexibleArgs(
          rest,
          booleanFlags: const <String>{'json'},
        );
        return harness.list(
          json: parsed.flag('json'),
          write: io.write,
          error: io.error,
        );
      case 'prepare':
        final _FlexibleArgs parsed = _parseFlexibleArgs(rest);
        final String instance = _resolveGameplayInstance(
          parsed.option('instance') ??
              (parsed.positionals.isEmpty ? null : parsed.positionals.first),
        );
        await _prepareGameplayInstance(_activeConsumer, instance, io);
        return 0;
      case 'run':
        return _dispatchGameplayRun(rest, harness, io);
      case 'swarm':
        return _dispatchGameplaySwarm(rest, harness, io);
      case 'sessions':
        return _dispatchGameplaySessions(rest, harness, io);
      case 'sessions-host':
        return _sessionHost(rest, harness, io);
      case 'swarm-profiles':
        return harness.swarmProfiles(
          json: rest.contains('--json'),
          write: io.write,
          error: io.error,
        );
      default:
        throw _NativeCommandException(
          'Usage: gameplay <setup|doctor|list|prepare|run|swarm|swarm-profiles|sessions> ...',
          2,
        );
    }
  }

  Future<int> _dispatchGameplayRun(
    List<String> args,
    GameplayTestService harness,
    _NativeIoBuffer io,
  ) async {
    final _FlexibleArgs parsed = _parseFlexibleArgs(
      args,
      booleanFlags: const <String>{
        'json',
        'no-op',
        'no-viewer',
        'prepare',
        'start',
        'stop-after',
      },
    );
    final bool json = parsed.flag('json');
    final _NativeIoBuffer operationIo = json
        ? _NativeIoBuffer(stream: false)
        : io;
    final String? scenario =
        parsed.option('scenario') ??
        (parsed.positionals.isEmpty ? null : parsed.positionals.first);
    if (scenario == null || scenario.trim().isEmpty) {
      throw _NativeCommandException(
        'Usage: gameplay run <scenario> [instance] [--start] [--stop-after]',
        2,
      );
    }
    final String? positionalInstance = parsed.positionals.length > 1
        ? parsed.positionals[1]
        : null;
    final String instance = _resolveGameplayInstance(
      parsed.option('instance') ?? positionalInstance,
    );
    final ConsumerProfile profile = _activeConsumer;
    if (!_instanceExists(profile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }

    _ensureGameInstance(profile, instance, 'run gameplay on');
    _ensureNetworkDetached(profile, instance, action: 'run gameplay');

    final String auth = (parsed.option('auth') ?? 'offline').toLowerCase();
    if (auth != 'offline' && auth != 'microsoft') {
      throw _NativeCommandException('--auth must be offline or microsoft', 2);
    }
    if (auth == 'offline' && !_instanceIsolated(profile, instance)) {
      throw _NativeCommandException(
        'Offline gameplay testing is restricted to isolated instances: $instance',
        2,
      );
    }

    RuntimeState state = await _runtimeStateOf(profile, instance);
    if (parsed.flag('prepare')) {
      if (state != RuntimeState.stopped) {
        throw _NativeCommandException(
          'Stop $instance before using --prepare',
          2,
        );
      }
      await _prepareGameplayInstance(profile, instance, operationIo);
    }
    if (auth == 'offline' &&
        _instanceGetProperty(profile, instance, 'online-mode') != 'false') {
      throw _NativeCommandException(
        'Offline gameplay auth is not prepared. Run: gameplay prepare $instance',
        2,
      );
    }

    final int startupTimeout = _gameplayPositiveSeconds(
      parsed.option('startup-timeout'),
      fallback: 180,
      option: '--startup-timeout',
    );
    final int assertionTimeout = _gameplayPositiveSeconds(
      parsed.option('assertion-timeout'),
      fallback: 10,
      option: '--assertion-timeout',
    );
    final int connectTimeout = _gameplayPositiveSeconds(
      parsed.option('connect-timeout'),
      fallback: 30,
      option: '--connect-timeout',
    );
    final int scenarioTimeout = _gameplayPositiveSeconds(
      parsed.option('timeout'),
      fallback: 30,
      option: '--timeout',
    );
    final int? viewerPort = _gameplayOptionalPort(
      parsed.option('viewer-port'),
      option: '--viewer-port',
    );
    final String username =
        parsed.option('username') ??
        'VolmitQA${_instanceGetServerPort(profile, instance) % 10000}';
    if (auth == 'offline' &&
        !RegExp(r'^[A-Za-z0-9_]{1,16}$').hasMatch(username)) {
      throw _NativeCommandException(
        'Offline --username must be 1-16 letters, numbers, or underscores',
        2,
      );
    }
    if (state == RuntimeState.stopped && !parsed.flag('start')) {
      throw _NativeCommandException(
        '$instance is stopped. Start it first or pass --start.',
        2,
      );
    }

    final bool wasRunning = state != RuntimeState.stopped;
    bool startedHere = false;
    try {
      if (state == RuntimeState.stopped) {
        await _runtimeStart(profile, instance, operationIo);
        startedHere = true;
      }

      final MinecraftPingResult? ping = await _awaitMinecraftPing(
        profile,
        instance,
        timeout: Duration(seconds: startupTimeout),
      );
      if (ping == null) {
        throw _NativeCommandException(
          '$instance did not become ready within ${startupTimeout}s',
          1,
        );
      }
      if (!json) {
        io.write(
          '[OK] Gameplay target ready: $instance ${ping.versionName} '
          '(${ping.online}/${ping.max} players)',
        );
      }

      if (auth == 'offline' && !parsed.flag('no-op')) {
        final bool opEnabled = Platform.isWindows
            ? await _instanceSendRconCommand(profile, instance, 'op $username')
            : (await _runProcess('tmux', <String>[
                    'send-keys',
                    '-t',
                    _tmuxTarget(_tmuxSessionName(profile, instance)),
                    'op $username',
                    'Enter',
                  ])).exitCode ==
                  0;
        if (!opEnabled) {
          throw _NativeCommandException(
            'Failed to grant operator status to $username',
            1,
          );
        }
        if (!json) {
          io.write('[OK] Gameplay bot operator enabled: $username');
        }
      }

      final String configuredHost = _instanceGetServerIp(profile, instance);
      final String host =
          configuredHost == '0.0.0.0' ||
              configuredHost == '::' ||
              configuredHost.trim().isEmpty
          ? '127.0.0.1'
          : configuredHost;
      final String? sourceVersion = _serverSource(profile, instance)['mc'];
      final String profilesFolder =
          parsed.option('profiles-folder') ??
          p.join(
            Platform.environment['HOME'] ?? context.rootDir,
            '.multiplexor',
            'mineflayer-profiles',
          );
      final GameplayTestRun run = GameplayTestRun(
        artifactsDirectory: p.join(
          _consumerRoot(profile),
          'state',
          'gameplay-tests',
          instance,
        ),
        assertionTimeoutSeconds: assertionTimeout,
        auth: auth,
        command: parsed.option('command'),
        connectTimeoutSeconds: connectTimeout,
        effect: parsed.option('effect'),
        expected: parsed.option('expect'),
        host: host,
        instance: instance,
        json: json,
        logPath: _runtimeLogFile(profile, instance),
        instanceDirectory: _instanceDir(profile, instance),
        port: _instanceGetServerPort(profile, instance),
        profilesFolder: auth == 'microsoft' ? profilesFolder : null,
        scenario: File(scenario).existsSync()
            ? File(scenario).absolute.path
            : scenario,
        timeoutSeconds: scenarioTimeout,
        username: username,
        version: parsed.option('version') ?? sourceVersion,
        viewerEnabled: !parsed.flag('no-viewer'),
        viewerPort: viewerPort,
      );
      return await harness.run(run: run, write: io.write, error: io.error);
    } finally {
      if (startedHere && parsed.flag('stop-after')) {
        await _runtimeStop(profile, instance, operationIo);
      } else if (parsed.flag('stop-after') && wasRunning && !json) {
        io.write(
          '[INFO] $instance was already running; --stop-after left it running',
        );
      }
    }
  }

  String _resolveGameplayInstance(String? input) {
    final String? instance = input?.trim().isNotEmpty == true
        ? input!.trim()
        : _currentInstance(_activeConsumer);
    if (instance == null || instance.isEmpty) {
      throw _NativeCommandException('No active instance set', 2);
    }
    return instance;
  }

  Future<void> _prepareGameplayInstance(
    ConsumerProfile profile,
    String instance,
    _NativeIoBuffer io,
  ) async {
    _ensureGameInstance(profile, instance, 'prepare gameplay on');
    _ensureNetworkDetached(profile, instance, action: 'prepare gameplay');
    if (!_instanceExists(profile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }
    if (!_instanceIsolated(profile, instance)) {
      throw _NativeCommandException(
        'Gameplay preparation is restricted to isolated instances: $instance',
        2,
      );
    }
    if (await _runtimeStateOf(profile, instance) != RuntimeState.stopped) {
      throw _NativeCommandException(
        'Stop $instance before gameplay preparation',
        2,
      );
    }
    _instanceSetProperties(profile, instance, const <String, String>{
      'enforce-secure-profile': 'false',
      'enforce-whitelist': 'false',
      'online-mode': 'false',
      'server-ip': '127.0.0.1',
      'spawn-protection': '0',
      'white-list': 'false',
    });
    io.write(
      '[OK] Gameplay auth prepared: $instance '
      '(isolated, loopback-only, offline auth)',
    );
  }

  int _gameplayPositiveSeconds(
    String? raw, {
    required int fallback,
    required String option,
  }) {
    if (raw == null) {
      return fallback;
    }
    final int? value = int.tryParse(raw);
    if (value == null || value < 1) {
      throw _NativeCommandException('$option must be a positive integer', 2);
    }
    return value;
  }

  int? _gameplayOptionalPort(String? raw, {required String option}) {
    if (raw == null) {
      return null;
    }
    final int? value = int.tryParse(raw);
    if (value == null || value < 1 || value > 65535) {
      throw _NativeCommandException('$option must be between 1 and 65535', 2);
    }
    return value;
  }

  Future<int> _dispatchInstanceDeleteAll(
    ConsumerProfile profile,
    List<String> args,
    _NativeIoBuffer io,
  ) async {
    final everywhere = args.contains('--everywhere');
    final force = args.contains('--force');
    final extras = args
        .where((a) => a != '--everywhere' && a != '--force')
        .toList();
    if (extras.isNotEmpty) {
      throw _NativeCommandException(
        'Usage: instance delete-all [--everywhere] [--force]',
        2,
      );
    }

    if (!everywhere) {
      await _instanceDeleteAll(
        profile,
        interactive: io.stream && !force,
        io: io,
      );
      io.write('[OK] Deleted all instances');
      return 0;
    }

    if (io.stream &&
        !force &&
        !_confirmLine(
          'Delete EVERY instance across plugin/forge/fabric/neoforge?',
        )) {
      throw _NativeCommandException('Wipe cancelled', 1);
    }

    final profiles = <ConsumerProfile>[
      ConsumerProfile.plugin,
      ConsumerProfile.forge,
      ConsumerProfile.fabric,
      ConsumerProfile.neoforge,
    ];
    bool failed = false;
    for (final p in profiles) {
      try {
        await _instanceDeleteAll(p, interactive: false, io: io);
        io.write('[OK] Deleted all instances in ${p.shortName}');
      } catch (e) {
        failed = true;
        io.error('[WARN] Failed wiping ${p.shortName}: $e');
      }
    }
    if (failed) {
      io.error('[ERROR] Wipe incomplete; some instances could not be deleted.');
      return 1;
    }
    io.write('[OK] Wipe complete across all consumers');
    return 0;
  }

  Future<int> _dispatchInstanceOpen(
    ConsumerProfile profile,
    List<String> args,
    _NativeIoBuffer io,
  ) async {
    final name = args.isNotEmpty ? args.first : _currentInstance(profile);
    if (name == null || name.isEmpty) {
      throw _NativeCommandException('No active instance set', 2);
    }
    if (!_instanceExists(profile, name)) {
      throw _NativeCommandException('Instance not found: $name', 2);
    }
    final dir = _instanceDir(profile, name);
    final opener = _folderOpenerCommand();
    if (opener == null) {
      throw _NativeCommandException(
        'No file-manager opener found for this platform',
        1,
      );
    }
    final result = await Process.run(opener.executable, <String>[
      ...opener.prefixArgs,
      dir,
    ]);
    // Windows explorer.exe returns 1 even on success; treat that as fine.
    final ok = result.exitCode == 0 || Platform.isWindows;
    if (!ok) {
      throw _NativeCommandException(
        'Failed to open folder ($dir): ${result.stderr}',
        result.exitCode == 0 ? 1 : result.exitCode,
      );
    }
    io.write('[OK] Opened: $dir');
    return 0;
  }

  Future<int> _dispatchInstanceIsolated(
    ConsumerProfile profile,
    List<String> args,
    _NativeIoBuffer io,
  ) async {
    if (args.isEmpty) {
      final current = _currentInstance(profile);
      if (current == null) {
        throw _NativeCommandException('No active instance set', 2);
      }
      io.write(_instanceIsolated(profile, current) ? 'true' : 'false');
      return 0;
    }
    final name = args.first;
    if (!_instanceExists(profile, name)) {
      throw _NativeCommandException('Instance not found: $name', 2);
    }

    if (args.length == 1) {
      io.write(_instanceIsolated(profile, name) ? 'true' : 'false');
      return 0;
    }

    final raw = args[1].trim().toLowerCase();
    final bool? requested = raw == 'true'
        ? true
        : raw == 'false'
        ? false
        : null;
    if (requested == null) {
      throw _NativeCommandException(
        'Usage: instance isolated [name] [true|false]',
        2,
      );
    }

    _ensureNetworkDetached(profile, name, action: 'change isolation');
    final source = Map<String, String>.from(_serverSource(profile, name));
    if (requested) {
      source['isolated'] = 'true';
    } else {
      source.remove('isolated');
    }
    _writeServerSource(_instanceDir(profile, name), fields: source);
    if (requested) {
      io.write('[OK] $name is now isolated (dropins + iris + shared ops off)');
    } else {
      // Rewire shared state for de-isolated plugin consumers.
      if (_isPluginConsumer(profile)) {
        _irisPacksLinkInstance(profile, name);
      }
      _instanceEnsureSharedPluginOps(profile, name);
      io.write('[OK] $name is no longer isolated');
    }
    return 0;
  }

  (String?, String?) _parseNameAndPin(List<String> args) {
    String? name;
    String? pin;
    for (var i = 0; i < args.length; i++) {
      final a = args[i];
      if (a == '--pin') {
        if (i + 1 < args.length) {
          pin = args[++i].trim();
        }
      } else if (a.startsWith('--pin=')) {
        pin = a.substring('--pin='.length).trim();
      } else if (!a.startsWith('-') && name == null) {
        name = a;
      }
    }
    return (name, pin);
  }

  String? _validatePin(String pin) {
    if (pin.length < 4 || pin.length > 12) {
      return 'PIN must be 4-12 digits';
    }
    if (!RegExp(r'^\d+$').hasMatch(pin)) {
      return 'PIN must contain digits only';
    }
    return null;
  }

  /// Asks [question] on one line. Enter, `y`, or `yes` confirms.
  bool _confirmLine(String question) {
    stdout.write('$question [Y/n]: ');
    final String answer = stdin.readLineSync()?.trim().toLowerCase() ?? 'n';
    return answer.isEmpty || answer == 'y' || answer == 'yes';
  }

  /// Reads a PIN without echo. Raw mode delivers Ctrl+C as a key instead of
  /// a signal, so the terminal is always restored before the prompt ends.
  String _promptHidden(String message) {
    stdout.write(message);
    final TermIo term = TermIo.instance;
    if (!term.hasTerminal) {
      // Redirected output rules out raw mode; still keep a typed PIN hidden.
      bool? echo;
      try {
        if (stdin.hasTerminal) {
          echo = stdin.echoMode;
          stdin.echoMode = false;
        }
      } on StdinException {
        echo = null;
      }
      try {
        return (stdin.readLineSync() ?? '').trim();
      } finally {
        if (echo != null) {
          try {
            stdin.echoMode = echo;
          } on StdinException {
            // The terminal went away.
          }
        }
        stdout.writeln();
      }
    }
    term.setRawMode(true);
    try {
      return readPromptLine(
        readEvent: term.readEvent,
        redraw: (LineEditor _, String? _) {},
      ).trim();
    } on PromptBackNavigation {
      throw _NativeCommandException('Cancelled', 130);
    } on TermInputUnavailable {
      throw _NativeCommandException('No terminal input for the PIN', 2);
    } finally {
      // Leave raw mode before the newline: with OPOST off it would not
      // return the carriage.
      term.setRawMode(false);
      stdout.writeln();
    }
  }

  String _promptPinTwice() {
    final first = _promptHidden('Set a PIN (4-12 digits): ');
    final err = _validatePin(first);
    if (err != null) {
      throw _NativeCommandException(err, 2);
    }
    final second = _promptHidden('Confirm PIN: ');
    if (first != second) {
      throw _NativeCommandException('PINs do not match', 2);
    }
    return first;
  }

  Future<int> _dispatchInstanceLocked(
    ConsumerProfile profile,
    List<String> args,
    _NativeIoBuffer io,
  ) async {
    final name = args.isNotEmpty ? args.first : _currentInstance(profile);
    if (name == null || name.isEmpty) {
      throw _NativeCommandException('No active instance set', 2);
    }
    if (!_instanceExists(profile, name)) {
      throw _NativeCommandException('Instance not found: $name', 2);
    }
    io.write(_instanceLocked(profile, name) ? 'true' : 'false');
    return 0;
  }

  Future<int> _dispatchInstanceLock(
    ConsumerProfile profile,
    List<String> args,
    _NativeIoBuffer io,
  ) async {
    final (parsedName, parsedPin) = _parseNameAndPin(args);
    final name = parsedName ?? _currentInstance(profile);
    if (name == null || name.isEmpty) {
      throw _NativeCommandException(
        'Usage: instance lock <name> [--pin <digits>]',
        2,
      );
    }
    if (!_instanceExists(profile, name)) {
      throw _NativeCommandException('Instance not found: $name', 2);
    }
    if (_instanceLocked(profile, name)) {
      throw _NativeCommandException('Instance "$name" is already locked', 2);
    }

    var pin = parsedPin;
    if ((pin == null || pin.isEmpty) && io.stream) {
      pin = _promptPinTwice();
    }
    if (pin == null || pin.isEmpty) {
      throw _NativeCommandException(
        'A PIN is required to lock. Pass --pin <digits> (4-12 digits).',
        2,
      );
    }
    final err = _validatePin(pin);
    if (err != null) {
      throw _NativeCommandException(err, 2);
    }
    _instanceLock(profile, name, pin);
    io.write(
      '[OK] $name is locked; delete and factory reset are blocked. '
      'Unlock with: instance unlock $name',
    );
    return 0;
  }

  Future<int> _dispatchInstanceUnlock(
    ConsumerProfile profile,
    List<String> args,
    _NativeIoBuffer io,
  ) async {
    final (parsedName, parsedPin) = _parseNameAndPin(args);
    final name = parsedName ?? _currentInstance(profile);
    if (name == null || name.isEmpty) {
      throw _NativeCommandException(
        'Usage: instance unlock <name> [--pin <digits>]',
        2,
      );
    }
    if (!_instanceExists(profile, name)) {
      throw _NativeCommandException('Instance not found: $name', 2);
    }
    if (!_instanceLocked(profile, name)) {
      throw _NativeCommandException('Instance "$name" is not locked', 2);
    }

    var pin = parsedPin;
    if ((pin == null || pin.isEmpty) && io.stream) {
      pin = _promptHidden('Enter PIN to unlock $name: ');
    }
    if (pin == null || pin.isEmpty) {
      throw _NativeCommandException(
        'A PIN is required to unlock. Pass --pin <digits>.',
        2,
      );
    }
    if (!_instancePinMatches(profile, name, pin)) {
      throw _NativeCommandException('Incorrect PIN', 2);
    }
    _instanceUnlock(profile, name);
    io.write('[OK] $name is unlocked');
    return 0;
  }

  _FolderOpener? _folderOpenerCommand() {
    if (Platform.isMacOS) {
      return const _FolderOpener('open');
    }
    if (Platform.isLinux) {
      return const _FolderOpener('xdg-open');
    }
    if (Platform.isWindows) {
      return const _FolderOpener('explorer', prefixArgs: <String>[]);
    }
    return null;
  }

  Future<int> _dispatchInstancePort(
    ConsumerProfile profile,
    List<String> args,
    _NativeIoBuffer io,
  ) async {
    if (args.isEmpty) {
      final active = _currentInstance(profile);
      if (active == null) {
        throw _NativeCommandException('No active instance set', 2);
      }
      io.write('${_instanceGetServerPort(profile, active)}');
      return 0;
    }

    if (args.length == 1) {
      final one = args[0];
      if (_instanceExists(profile, one)) {
        io.write('${_instanceGetServerPort(profile, one)}');
        return 0;
      }

      if (_looksNumeric(one)) {
        final active = _currentInstance(profile);
        if (active == null) {
          throw _NativeCommandException('No active instance set', 2);
        }
        _ensureNetworkDetached(profile, active, action: 'change port');
        _instanceSetServerPort(profile, active, int.parse(one));
        io.write('[OK] Server port for $active set to $one');
        return 0;
      }

      throw _NativeCommandException('Instance not found: $one', 2);
    }

    if (args.length == 2) {
      final instance = args[0];
      final portText = args[1];
      if (!_instanceExists(profile, instance)) {
        throw _NativeCommandException('Instance not found: $instance', 2);
      }
      if (!_looksNumeric(portText)) {
        throw _NativeCommandException('Port must be numeric', 2);
      }
      _ensureNetworkDetached(profile, instance, action: 'change port');
      _instanceSetServerPort(profile, instance, int.parse(portText));
      io.write('[OK] Server port for $instance set to $portText');
      return 0;
    }

    throw _NativeCommandException('Usage: instance port [instance] [port]', 2);
  }

  Future<int> _dispatchServer(
    List<String> args,
    _NativeIoBuffer io, {
    String? creationToken,
  }) async {
    if (args.isEmpty) {
      throw _NativeCommandException(
        'Usage: server <create|create-many> ...',
        2,
      );
    }
    if (args.first == 'create-many') {
      return _dispatchServerCreateMany(args.sublist(1), io);
    }
    if (args.first != 'create') {
      throw _NativeCommandException(
        'Usage: server <create|create-many> ...',
        2,
      );
    }

    final rest = args.sublist(1);
    if (rest.isEmpty) {
      throw _NativeCommandException(
        'Usage: server create <name> [--type ...]',
        2,
      );
    }

    final name = rest.first;
    final _ServerCreateArguments createArguments = _parseServerCreateArguments(
      rest.sublist(1),
    );
    final Map<String, String> options = createArguments.options;

    final type = (options['type'] ?? 'purpur').toLowerCase();
    final jar = options['jar'];
    final profile = _activeConsumer;
    final isolated = options['isolated'] == 'true';
    final List<String> artifacts = createArguments.artifacts;
    final Set<String> mohistDropinSources =
        _resolveMohistDropinSourcesForCreate(
          type: type,
          isolated: isolated,
          options: options,
        );

    if (artifacts.isNotEmpty && !isolated) {
      throw _NativeCommandException(
        '--artifact is only valid with --isolated; subscribed instances receive drop-ins through sync.',
        2,
      );
    }
    final List<File> artifactSources = _resolveSelectedDropinArtifacts(
      profile,
      artifacts,
    );

    if (!_isKnownServerType(type) && (jar == null || jar.isEmpty)) {
      throw _NativeCommandException(
        'Unknown server type: $type. Use --jar <path> for custom server jars.',
        2,
      );
    }
    _ensureConsumerOwnsServerType(profile, type, command: 'server create');

    if (jar != null && jar.isNotEmpty) {
      await _serverCreateFromJar(
        profile,
        name,
        type: type,
        jarPath: jar,
        minecraft: options['mc'],
        importJar: true,
        creationToken: creationToken,
        retainCreationOwner: creationToken != null,
        isolated: isolated,
        io: io,
      );
      _configureMohistDropins(
        profile,
        name,
        type: type,
        sources: mohistDropinSources,
        io: io,
      );
      _copySelectedDropinArtifacts(profile, name, artifactSources, io);
      io.write(
        '[OK] Server instance created: $name ($type, port ${_instanceGetServerPort(profile, name)}${isolated ? ', isolated' : ''})',
      );
      return 0;
    }

    final requestedMc = options['mc'];
    final mc = requestedMc?.trim().isNotEmpty == true
        ? requestedMc!
        : await _resolveLatestMcVersion(type);

    final autoBuild = options['auto-build'] == 'true';
    var jarPath = _findCachedJar(
      profile,
      type: type,
      mc: mc,
      allowLatestFallback: requestedMc == null,
    );
    if (autoBuild) {
      io.write('[INFO] Refreshing $type for mc=$mc from upstream sources');
      jarPath = await _buildTarget(
        profile,
        type,
        _serverCreateBuildOptions(options, mc),
        io,
      );
    }
    if (jarPath == null) {
      throw _NativeCommandException(
        'No cached jar for $type mc=$mc in ${_buildDir(profile, type)}. Run build $type --mc $mc, use server create $name --type $type --mc $mc --auto-build, or use --jar <path>.',
        2,
      );
    }

    await _serverCreateFromJar(
      profile,
      name,
      type: type,
      jarPath: jarPath,
      minecraft: requestedMc ?? (autoBuild ? mc : null),
      creationToken: creationToken,
      retainCreationOwner: creationToken != null,
      isolated: isolated,
      io: io,
    );
    _configureMohistDropins(
      profile,
      name,
      type: type,
      sources: mohistDropinSources,
      io: io,
    );
    _copySelectedDropinArtifacts(profile, name, artifactSources, io);
    io.write(
      '[OK] Server instance created: $name ($type mc=$mc, port ${_instanceGetServerPort(profile, name)}${isolated ? ', isolated' : ''})',
    );
    return 0;
  }

  Future<int> _dispatchServerCreateMany(
    List<String> args,
    _NativeIoBuffer io,
  ) async {
    io.inlineProgress = false;
    final options = _parseOptions(args);
    final typesRaw = options['types'];
    if (typesRaw == null || typesRaw.trim().isEmpty) {
      throw _NativeCommandException(
        'Usage: server create-many --types <a,b,c> [--prefix N] [--mc v] [--auto-build] [--isolated]',
        2,
      );
    }
    final List<String> types = typesRaw
        .split(',')
        .map((s) => s.trim().toLowerCase())
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    if (types.isEmpty) {
      throw _NativeCommandException('--types list is empty', 2);
    }

    final prefix = options['prefix']?.trim() ?? '';
    final mcOverride = options['mc']?.trim();
    final autoBuild = options['auto-build'] == 'true';
    final isolated = options['isolated'] == 'true';

    int succeeded = 0;
    int skipped = 0;
    final Set<String> plannedTypes = <String>{};
    final Set<int> reservedPorts = <int>{};
    final List<({String type, String name, ConsumerProfile profile, int port})>
    targets =
        <({String type, String name, ConsumerProfile profile, int port})>[];
    for (final String type in types) {
      final String name = prefix.isEmpty ? type : '$prefix-$type';
      try {
        final ConsumerProfile profile = _consumerForServerType(type);
        if (!plannedTypes.add(type)) {
          io.write('[SKIP] $name is already included in this batch');
          skipped++;
          continue;
        }
        if (_instanceExists(profile, name)) {
          io.write('[SKIP] $name already exists in ${profile.shortName}');
          skipped++;
          continue;
        }
        final int port = await _findAvailableServerPort(
          profile,
          name,
          avoidPorts: reservedPorts,
        );
        reservedPorts.add(port);
        targets.add((type: type, name: name, profile: profile, port: port));
      } on _NativeCommandException catch (error) {
        io.error('[WARN] $type failed: ${error.message}');
        skipped++;
      } catch (error) {
        io.error('[WARN] $type failed: $error');
        skipped++;
      }
    }

    Future<void> createTarget(
      ({String type, String name, ConsumerProfile profile, int port}) target,
    ) async {
      final String type = target.type;
      final String name = target.name;
      final ConsumerProfile profile = target.profile;
      try {
        final String mc = mcOverride != null && mcOverride.isNotEmpty
            ? mcOverride
            : await _resolveLatestMcVersion(type);

        String? jarPath = _findCachedJar(
          profile,
          type: type,
          mc: mc,
          allowLatestFallback: mcOverride == null,
        );
        final bool buildRequired = autoBuild || jarPath == null;
        if (buildRequired) {
          io.write('[INFO] Refreshing $type for mc=$mc from upstream sources');
          jarPath = await _buildTarget(
            profile,
            type,
            _serverCreateBuildOptions(<String, String>{'mc': mc}, mc),
            io,
          );
        }
        await _serverCreateFromJar(
          profile,
          name,
          type: type,
          jarPath: jarPath,
          minecraft: mcOverride ?? (buildRequired ? mc : null),
          isolated: isolated,
          port: target.port,
          io: io,
        );
        _configureMohistDropins(
          profile,
          name,
          type: type,
          sources: type == 'mohist' && !isolated
              ? const <String>{'mods', 'plugins'}
              : const <String>{},
          io: io,
        );
        io.write(
          '[OK] Created $name ($type mc=$mc, port ${_instanceGetServerPort(profile, name)}, ${profile.shortName}${isolated ? ', isolated' : ''})',
        );
        succeeded++;
      } on _NativeCommandException catch (e) {
        io.error('[WARN] $type failed: ${e.message}');
        skipped++;
      } catch (e) {
        io.error('[WARN] $type failed: $e');
        skipped++;
      }
    }

    await boundedMap(targets, createTarget);
    io.write('[OK] create-many done: $succeeded created, $skipped skipped');
    return succeeded > 0 ? 0 : 1;
  }

  Future<int> _dispatchRuntime(List<String> args, _NativeIoBuffer io) async {
    final sub = args.isEmpty ? 'status' : args.first;
    final rest = args.isEmpty ? const <String>[] : args.sublist(1);
    final profile = _activeConsumer;

    switch (sub) {
      case 'host':
        if (!Platform.isWindows || rest.length != 2) {
          throw _NativeCommandException('Internal runtime host misuse', 2);
        }
        await _runtimeWindowsHost(profile, rest[0], rest[1]);
        return 0;
      case 'restart-worker':
        if (!Platform.isWindows || rest.length != 2) {
          throw _NativeCommandException('Internal restart worker misuse', 2);
        }
        await _runtimeWindowsRestartWorker(profile, rest[0], rest[1], io);
        return 0;
      case 'resume-restart':
        if (rest.length != 1) {
          throw _NativeCommandException('Internal restart resume misuse', 2);
        }
        await _runtimeStart(profile, rest.single, io, resumeRestart: true);
        return 0;
      case 'start':
        final parsed = _parseRuntimeTargetArgs(rest, allowNoConsole: true);
        await _runtimeStart(profile, parsed.instance, io);
        if (!parsed.noConsole) {
          await _runtimeConsole(profile, parsed.instance, io);
        }
        return 0;
      case 'console':
        final parsed = _parseRuntimeTargetArgs(rest, allowNoConsole: false);
        await _runtimeConsole(profile, parsed.instance, io);
        return 0;
      case 'consoles':
      case 'console-all':
        await _runtimeConsoles(profile, io, layout: 'grid');
        return 0;
      case 'consoles-lateral':
      case 'console-lateral':
        await _runtimeConsoles(profile, io, layout: 'lateral');
        return 0;
      case 'stop':
        final bool force = rest.contains('--force');
        final bool graceful = rest.contains('--graceful');
        final List<String> stopPositional = rest
            .where((String a) => a != '--graceful' && a != '--force')
            .toList(growable: false);
        if ((force && graceful) || stopPositional.length > 1) {
          throw _NativeCommandException(
            'Usage: runtime stop [instance] [--graceful|--force]',
            2,
          );
        }
        final String? stopTarget = stopPositional.isNotEmpty
            ? stopPositional.first
            : null;
        if (force) {
          await _runtimeForceStop(profile, stopTarget, io);
        } else {
          await _runtimeStop(profile, stopTarget, io, graceful: graceful);
        }
        return 0;
      case 'command':
        if (rest.length < 2) {
          throw _NativeCommandException(
            'Usage: runtime command <instance> <command...>',
            2,
          );
        }
        await _runtimeCommand(profile, rest.first, rest.skip(1).join(' '), io);
        return 0;
      case 'restart':
        final restartParsed = _parseRuntimeTargetArgs(
          rest,
          allowNoConsole: true,
        );
        final target = restartParsed.instance ?? _currentInstance(profile);
        if (target == null || target.isEmpty) {
          throw _NativeCommandException('No active instance set', 2);
        }
        await _runtimeStop(profile, target, io);
        await _runtimeStart(profile, target, io);
        if (!restartParsed.noConsole) {
          await _runtimeConsole(profile, target, io);
        }
        return 0;
      case 'status':
        await _runtimeStatus(profile, rest.isNotEmpty ? rest.first : null, io);
        return 0;
      case 'stats':
        await _runtimeStats(profile, rest.isNotEmpty ? rest.first : null, io);
        return 0;
      case 'list':
        for (final name in await _runtimeListRunning(profile)) {
          io.write(name);
        }
        return 0;
      case 'states':
        final List<String>
        rows = await boundedMap<String, String>(_instanceNames(profile), (
          String name,
        ) async {
          final RuntimeState state = await _runtimeStateOf(profile, name);
          final int port = _instanceGetServerPort(profile, name);
          final int? pid = _readPid(_runtimeServerPidFile(profile, name));
          final String locked = _instanceLocked(profile, name)
              ? 'locked'
              : 'unlocked';
          final String isolated = _instanceIsolated(profile, name)
              ? 'isolated'
              : 'shared';
          return '$name\t${state.name}\t$port\t${pid ?? '-'}\t$locked\t$isolated';
        });
        for (final String row in rows) {
          io.write(row);
        }
        return 0;
      case 'metrics':
        return _runtimeMetrics(profile, io);
      case 'settings':
        return _dispatchRuntimeSettings(profile, rest, io);
      default:
        throw _NativeCommandException(
          'Usage: runtime <console|consoles|consoles-lateral|command|start|stop|restart|status|stats|states|metrics|list|settings> [instance|args] (start/restart support --instance/--no-console; stop supports --graceful/--force)',
          2,
        );
    }
  }

  Future<int> _dispatchRuntimeSettings(
    ConsumerProfile profile,
    List<String> args,
    _NativeIoBuffer io,
  ) async {
    final action = args.isEmpty ? 'show' : args.first;
    final List<String> rest = args.isEmpty ? <String>[] : args.sublist(1);
    String? instance;
    for (int index = 0; index < rest.length; index++) {
      if (rest[index] != '--instance') continue;
      if (instance != null || index + 1 >= rest.length) {
        throw _NativeCommandException('Use --instance <name> once', 2);
      }
      instance = rest[index + 1];
      rest.removeRange(index, index + 2);
      index--;
    }
    if (instance != null && !_instanceExists(profile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }
    final bool takesValue = action.startsWith('set-');
    if (rest.length != (takesValue ? 1 : 0)) {
      throw _NativeCommandException(
        'Usage: runtime settings $action${takesValue ? ' <value>' : ''} [--instance <name>]',
        2,
      );
    }
    var settings = _runtimeSettingsLoad(
      profile,
      instance: instance,
      includeEnvironment: action == 'show' || action == 'check',
    );
    final Map<String, Set<String>> changedKeys = <String, Set<String>>{
      'set-heap': <String>{'HEAP_SIZE'},
      'set-preset': <String>{'JVM_PROFILE', 'JVM_ARGS'},
      'set-java': <String>{'JAVA_EXECUTABLE'},
      'set-wrap': <String>{'NO_LINE_WRAP'},
      'set-log-format': <String>{'CONSOLE_LOG_FORMAT'},
    };
    void save() => _runtimeSettingsSave(
      profile,
      settings,
      instance: instance,
      keys: changedKeys[action],
    );

    switch (action) {
      case 'show':
        io.write(
          'scope:          ${instance ?? '${profile.shortName} defaults'}',
        );
        io.write('java executable: ${settings.javaExecutable}');
        io.write('heap size:      ${settings.heap}');
        io.write('flags profile:  ${settings.profile}');
        io.write('jvm args:       ${settings.jvmArgs}');
        io.write(
          'console wrap:   ${settings.noLineWrap ? 'off (long lines clip)' : 'on (default terminal wrap)'}',
        );
        io.write('console log:    ${settings.consoleLogFormat}');
        io.write(
          'settings file:  ${_runtimeSettingsFile(profile, instance: instance)}',
        );
        return 0;
      case 'check':
        final String executable = await _runtimeJavaPreflight(
          profile,
          instance,
        );
        io.write('[OK] Java executable: $executable');
        if (instance != null &&
            !_instanceIsVelocity(profile, instance) &&
            minimumMinecraftJava(_serverSource(profile, instance)['mc']) ==
                null) {
          io.write(
            '[INFO] Minecraft version is unknown; only the Java executable was checked',
          );
        }
        return 0;
      case 'set-java':
        final String executable = rest.single.trim();
        if (executable.isEmpty ||
            executable.contains('\n') ||
            executable.contains('\r')) {
          throw _NativeCommandException(
            'Java executable must be a command name or path',
            2,
          );
        }
        final String resolved =
            executable.contains('/') || executable.contains('\\')
            ? File(executable).absolute.path
            : executable;
        await _javaInspector(resolved);
        settings = settings.copyWith(javaExecutable: resolved);
        save();
        io.write('[OK] Java executable set to: $resolved');
        return 0;
      case 'presets':
        for (final preset in _runtimeSettingsPresets.keys) {
          io.write(preset);
        }
        return 0;
      case 'set-heap':
        if (rest.isEmpty || !_runtimeHeapLooksValid(rest.first)) {
          throw _NativeCommandException(
            'Heap must look like 2G, 4G, 8G, 12G...',
            2,
          );
        }
        settings = settings.copyWith(heap: rest.first.toUpperCase());
        save();
        io.write('[OK] Heap size set to: ${settings.heap}');
        return 0;
      case 'set-preset':
        if (rest.isEmpty) {
          throw _NativeCommandException(
            'Usage: runtime settings set-preset <aikar|vanilla|conservative>',
            2,
          );
        }
        final preset = rest.first.toLowerCase();
        final argsValue = _runtimeSettingsPresets[preset];
        if (argsValue == null) {
          throw _NativeCommandException(
            'Unknown JVM preset: $preset (expected: aikar|vanilla|conservative)',
            2,
          );
        }
        settings = settings.copyWith(profile: preset, jvmArgs: argsValue);
        save();
        io.write('[OK] JVM flag preset set to: ${settings.profile}');
        return 0;
      case 'set-wrap':
        if (rest.isEmpty) {
          throw _NativeCommandException(
            'Usage: runtime settings set-wrap <on|off>',
            2,
          );
        }
        final raw = rest.first.toLowerCase();
        final wrapOn = raw == 'on' || raw == 'true' || raw == 'yes';
        final wrapOff = raw == 'off' || raw == 'false' || raw == 'no';
        if (!wrapOn && !wrapOff) {
          throw _NativeCommandException(
            'Usage: runtime settings set-wrap <on|off>',
            2,
          );
        }
        settings = settings.copyWith(noLineWrap: !wrapOn);
        save();
        io.write(
          '[OK] Console line wrap ${wrapOn ? 'on' : 'off'} '
          '(takes effect on next runtime start)',
        );
        return 0;
      case 'set-log-format':
        if (rest.isEmpty) {
          throw _NativeCommandException(
            'Usage: runtime settings set-log-format <minimal|default>',
            2,
          );
        }
        final fmt = rest.first.toLowerCase();
        if (fmt != 'minimal' && fmt != 'default') {
          throw _NativeCommandException(
            'Usage: runtime settings set-log-format <minimal|default>',
            2,
          );
        }
        settings = settings.copyWith(consoleLogFormat: fmt);
        save();
        io.write(
          '[OK] Console log format set to: $fmt '
          '(log file always keeps full format; takes effect on next runtime start)',
        );
        return 0;
      case 'reset':
        if (instance != null) {
          File(
            _runtimeSettingsFile(profile, instance: instance),
          ).deleteSyncSafe();
        } else {
          settings = const _RuntimeSettingsData();
          save();
        }
        io.write('[OK] Runtime settings reset to defaults');
        return 0;
      default:
        throw _NativeCommandException(
          'Usage: runtime settings <show|check|presets|set-java|set-heap|set-preset|set-wrap|set-log-format|reset> [--instance <name>]',
          2,
        );
    }
  }

  Future<int> _dispatchPlugins(
    List<String> args,
    _NativeIoBuffer io, {
    required bool mods,
  }) async {
    final sub = args.isEmpty ? 'show-source' : args.first;
    final rest = args.isEmpty ? const <String>[] : args.sublist(1);
    final profile = _activeConsumer;

    if (mods && _isPluginConsumer(profile)) {
      throw _NativeCommandException(
        'The plugin consumer uses plugin drop-ins. Use: plugins <show-source|sync|copy|watch-start|watch-stop|watch-status>',
        2,
      );
    }
    if (!mods && !_isPluginConsumer(profile)) {
      throw _NativeCommandException(
        'The ${profile.shortName} consumer uses mod drop-ins. Use: mods <show-source|sync|copy|watch-start|watch-stop|watch-status>',
        2,
      );
    }

    switch (sub) {
      case 'show-source':
        io.write(_dropinsSource(profile, mods: mods));
        return 0;
      case 'copy':
        if (rest.isEmpty) {
          throw _NativeCommandException(
            'Usage: ${mods ? 'mods' : 'plugins'} copy <isolated-instance> --artifact <dropin.jar> [--artifact <dropin.jar> ...]',
            2,
          );
        }
        final String target = rest.first;
        final List<String> artifacts = <String>[];
        for (int index = 1; index < rest.length; index++) {
          if (rest[index] != '--artifact') {
            throw _NativeCommandException(
              'Unknown ${mods ? 'mods' : 'plugins'} copy arg: ${rest[index]}',
              2,
            );
          }
          if (index + 1 >= rest.length) {
            throw _NativeCommandException('Missing value for --artifact', 2);
          }
          artifacts.add(rest[++index]);
        }
        if (artifacts.isEmpty) {
          throw _NativeCommandException(
            'Select at least one drop-in with --artifact',
            2,
          );
        }
        if (!_instanceExists(profile, target)) {
          throw _NativeCommandException('Instance not found: $target', 2);
        }
        if (!_instanceIsolated(profile, target)) {
          throw _NativeCommandException(
            '$target is subscribed to shared drop-ins; use ${mods ? 'mods' : 'plugins'} sync $target instead',
            2,
          );
        }
        final List<File> artifactSources = _resolveSelectedDropinArtifacts(
          profile,
          artifacts,
        );
        _copySelectedDropinArtifacts(profile, target, artifactSources, io);
        return 0;
      case 'sync':
        var clean = false;
        var all = false;
        String? target;

        for (final arg in rest) {
          if (arg == '--clean') {
            clean = true;
            continue;
          }
          if (arg == '--all') {
            all = true;
            continue;
          }
          if (target == null) {
            target = arg;
            continue;
          }
          throw _NativeCommandException('Unknown plugins sync arg: $arg', 2);
        }

        if (all) {
          for (final instance in _instanceNames(profile)) {
            if (_instanceIsolated(profile, instance)) {
              io.write('[SKIP] $instance is isolated');
              continue;
            }
            final _DropinSyncReport report =
                _instanceSourceType(profile, instance) == 'mohist'
                ? _syncSubscribedDropinsInstance(
                    profile,
                    instance,
                    clean: clean,
                    strict: true,
                    preserveLocalChanges: false,
                  )
                : _pluginsSyncInstance(
                    profile,
                    instance,
                    clean: clean,
                    sourceModsOverride: mods,
                    strict: true,
                    preserveLocalChanges: false,
                  );
            io.write(
              '[OK] Copied ${report.copiedJars.length} jar(s) -> $instance',
            );
            if (report.copiedJars.isNotEmpty) {
              io.write('[INFO] Copied jars: ${report.copiedJars.join(', ')}');
            }
          }
          return 0;
        }

        target ??= _currentInstance(profile);
        if (target == null || target.isEmpty) {
          throw _NativeCommandException('No active instance set', 2);
        }
        if (_instanceIsolated(profile, target)) {
          io.write('[SKIP] $target is isolated; nothing to sync');
          return 0;
        }
        final _DropinSyncReport report =
            _instanceSourceType(profile, target) == 'mohist'
            ? _syncSubscribedDropinsInstance(
                profile,
                target,
                clean: clean,
                strict: true,
                preserveLocalChanges: false,
              )
            : _pluginsSyncInstance(
                profile,
                target,
                clean: clean,
                sourceModsOverride: mods,
                strict: true,
                preserveLocalChanges: false,
              );
        io.write('[OK] Copied ${report.copiedJars.length} jar(s) -> $target');
        if (report.copiedJars.isNotEmpty) {
          io.write('[INFO] Copied jars: ${report.copiedJars.join(', ')}');
        }
        return 0;
      case 'iris-packs-path':
        if (!_isPluginConsumer(profile)) {
          throw _NativeCommandException(
            'Iris packs are only used for plugin consumers',
            2,
          );
        }
        io.write(_irisSharedPacksDir(profile));
        return 0;
      case 'iris-packs-link':
        if (!_isPluginConsumer(profile)) {
          throw _NativeCommandException(
            'Iris packs are only used for plugin consumers',
            2,
          );
        }
        if (rest.isNotEmpty && rest.first == '--all') {
          for (final instance in _instanceNames(profile)) {
            if (_instanceIsolated(profile, instance)) {
              io.write('[SKIP] Iris packs: $instance is isolated');
              continue;
            }
            _irisPacksLinkInstance(profile, instance);
            io.write('[OK] Iris packs linked: $instance');
          }
          return 0;
        }
        final target = rest.isNotEmpty ? rest.first : _currentInstance(profile);
        if (target == null || target.isEmpty) {
          throw _NativeCommandException('No active instance set', 2);
        }
        if (_instanceIsolated(profile, target)) {
          throw _NativeCommandException(
            '$target is isolated; cannot link shared Iris packs',
            2,
          );
        }
        _irisPacksLinkInstance(profile, target);
        io.write('[OK] Iris packs linked: $target');
        return 0;
      case 'watch-start':
        return _pluginsWatchStart(profile, io, mods: mods);
      case 'watch-stop':
        return _pluginsWatchStop(profile, io, mods: mods);
      case 'watch-status':
        return _pluginsWatchStatus(profile, io, mods: mods);
      case 'watch-daemon':
        if (Platform.isWindows && rest.length != 1) {
          throw _NativeCommandException('Internal watcher misuse', 2);
        }
        if (!Platform.isWindows && rest.isNotEmpty) {
          throw _NativeCommandException('Internal watcher misuse', 2);
        }
        return _pluginsWatchDaemon(
          profile,
          io,
          mods: mods,
          ownerToken: rest.isEmpty ? null : rest.first,
        );
      default:
        throw _NativeCommandException(
          mods
              ? 'Usage: mods <show-source|sync|copy|watch-start|watch-stop|watch-status>'
              : 'Usage: plugins <show-source|sync|copy|iris-packs-path|iris-packs-link|watch-start|watch-stop|watch-status>',
          2,
        );
    }
  }

  Future<int> _dispatchConfig(List<String> args, _NativeIoBuffer io) async {
    final sub = args.isEmpty ? 'localize' : args.first;
    final rest = args.isEmpty ? const <String>[] : args.sublist(1);
    final profile = _activeConsumer;

    switch (sub) {
      case 'localize':
        if (rest.isNotEmpty && rest.first == '--all') {
          for (final instance in _instanceNames(profile)) {
            _configLinkInstance(profile, instance);
            io.write('[OK] Config localized: $instance');
          }
          return 0;
        }

        final target = rest.isNotEmpty ? rest.first : _currentInstance(profile);
        if (target == null || target.isEmpty) {
          throw _NativeCommandException('No active instance set', 2);
        }
        _configLinkInstance(profile, target);
        io.write('[OK] Config localized: $target');
        return 0;
      case 'status':
        final target = rest.isNotEmpty ? rest.first : _currentInstance(profile);
        if (target == null || target.isEmpty) {
          throw _NativeCommandException('No active instance set', 2);
        }
        _configStatus(profile, target, io);
        return 0;
      default:
        throw _NativeCommandException('Usage: config <localize|status>', 2);
    }
  }

  Future<int> _dispatchBuild(List<String> args, _NativeIoBuffer io) async {
    final sub = args.isEmpty ? 'list' : args.first;
    final rest = args.isEmpty ? const <String>[] : args.sublist(1);
    final profile = _activeConsumer;

    switch (sub) {
      case 'list':
        for (final type in _allBuildTypes) {
          final latest = _buildLatestJarPath(profile, type);
          if (latest == null) {
            io.write('$type: (not built)');
          } else {
            io.write('$type: $latest');
          }
        }
        return 0;
      case 'list-all':
        final target = rest.isEmpty ? 'all' : rest.first;
        await _buildListAll(profile, target, io);
        return 0;
      case 'latest':
        if (rest.isEmpty) {
          throw _NativeCommandException(
            'Usage: build latest <paper|purpur|folia|canvas|leaf|forge|mohist|fabric|neoforge|spigot>',
            2,
          );
        }
        final version = await _resolveLatestMcVersion(rest.first);
        io.write(version);
        return 0;
      case 'versions':
        final target = rest.isEmpty ? 'all' : rest.first;
        await _buildVersions(profile, target, io);
        return 0;
      case 'cache-info':
        final parsed = _parseFlexibleArgs(rest);
        final target = parsed.positionals.isEmpty
            ? 'all'
            : parsed.positionals.first;
        _buildCacheInfo(profile, target, parsed.option('mc'), io);
        return 0;
      case 'test-latest':
        final testOptions = _parseOptions(rest);
        await _buildTestLatest(profile, testOptions, io);
        return 0;
      case 'prune':
        final parsed = _parseFlexibleArgs(rest);
        final target = parsed.positionals.isEmpty
            ? 'all'
            : parsed.positionals.first;
        await _buildPrune(target, io);
        return 0;
      case 'paper':
      case 'purpur':
      case 'folia':
      case 'canvas':
      case 'leaf':
      case 'spigot':
      case 'forge':
      case 'mohist':
      case 'fabric':
      case 'neoforge':
        final buildOptions = _parseOptions(rest);
        _ensureConsumerOwnsServerType(profile, sub, command: 'build $sub');
        await _buildTarget(profile, sub, buildOptions, io);
        return 0;
      default:
        throw _NativeCommandException(
          'Usage: build <paper|purpur|folia|canvas|leaf|spigot|forge|mohist|fabric|neoforge|latest|list|list-all|versions|cache-info|test-latest|prune>',
          2,
        );
    }
  }

  Future<int> _dispatchStorage(List<String> args, _NativeIoBuffer io) async {
    final StorageSettings settings = StorageSettings(context.metadataDir);
    switch (args.firstOrNull ?? 'show') {
      case 'show':
        io.write(
          'Keep downloads cached: ${settings.keepDownloads ? 'on' : 'off'}',
        );
        final ({List<File> files, int bytes}) old = _oldServerLogs();
        if (old.files.isNotEmpty) {
          io.write('Logs of deleted servers: ${_formatBytes(old.bytes)}');
        }
        return 0;
      case 'clear-logs':
        final ({List<File> files, int bytes}) old = _oldServerLogs();
        for (final File file in old.files) {
          file.deleteSyncSafe();
        }
        io.write(
          '[OK] Cleared ${old.files.length} old '
          'log${old.files.length == 1 ? '' : 's'} (${_formatBytes(old.bytes)})',
        );
        return 0;
      case 'keep-downloads':
        final bool keep = switch (args.length == 2 ? args[1] : null) {
          'on' => true,
          'off' => false,
          _ => throw _NativeCommandException(
            'Usage: storage keep-downloads <on|off>',
            2,
          ),
        };
        settings.saveKeepDownloads(keep);
        io.write('[OK] Keep downloads cached: ${keep ? 'on' : 'off'}');
        if (!keep) {
          await _clearStoredDownloads(io);
        }
        return 0;
      default:
        throw _NativeCommandException(
          'Usage: storage [show|keep-downloads <on|off>|clear-logs]',
          2,
        );
    }
  }

  /// What the consoles of servers that no longer exist left behind.
  ({List<File> files, int bytes}) _oldServerLogs() {
    final List<File> files = <File>[];
    int bytes = 0;
    for (final ConsumerProfile profile in ConsumerProfile.values) {
      final Directory runtime = Directory(_runtimeDir(profile));
      if (!runtime.existsSync()) continue;
      final Set<String> owned = <String>{
        for (final String name in _instanceNames(profile)) ...<String>[
          p.basename(_runtimeLogFile(profile, name)),
          p.basename(_runtimeRestartLogFile(profile, name)),
          p.basename(_runtimeRestartCancelledFile(profile, name)),
        ],
      };
      for (final File file in runtime.listSync().whereType<File>()) {
        final String name = p.basename(file.path);
        if (owned.contains(name) ||
            !name.endsWith('.log') && !name.endsWith('.restart-cancelled')) {
          continue;
        }
        files.add(file);
        bytes += file.lengthSync();
      }
    }
    return (files: files, bytes: bytes);
  }

  Future<void> _clearStoredDownloads(_NativeIoBuffer io) async {
    if (!await ProjectBuildService(
      rootDirectory: context.rootDir,
    ).clearCache()) {
      io.write(
        '[INFO] A project build is running; its caches clear when the next build starts',
      );
    }
    for (final ConsumerProfile consumer in ConsumerProfile.values) {
      _pruneBuilds(consumer, null, io, qualifyConsumer: true);
      for (final String type in _allBuildTypes) {
        _pruneBuildToolsWorkDirs(consumer, type, io, qualifyConsumer: true);
      }
    }
  }

  Future<int> _dispatchDoctor(List<String> args, _NativeIoBuffer io) async {
    final parsed = _parseFlexibleArgs(
      args,
      booleanFlags: const <String>{'fix', 'json'},
    );
    if (parsed.positionals.isNotEmpty) {
      throw _NativeCommandException('Usage: doctor [--fix] [--json]', 2);
    }

    final fix = parsed.flag('fix');
    final json = parsed.flag('json');
    final checks = <_DoctorCheck>[];

    /// [fixable] marks what --fix repairs when it is missing.
    void add(String level, String name, String detail, {bool fixable = false}) {
      checks.add(
        _DoctorCheck(
          level: level,
          name: name,
          detail: detail,
          fixable: fixable && level != 'PASS',
        ),
      );
    }

    Future<void> requireTool(
      String executable,
      List<String> versionArgs,
    ) async {
      try {
        // Through the shell on Windows: the tools most worth reporting on
        // (dart, npm) are installed there as .bat/.cmd shims, which
        // CreateProcess cannot launch by itself, so a direct spawn calls
        // every one of them missing on a machine that has them all.
        final result = await Process.run(
          executable,
          versionArgs,
          runInShell: Platform.isWindows,
        );
        final output = '${result.stdout}\n${result.stderr}'
            .split('\n')
            .map((line) => line.trim())
            .where((line) => line.isNotEmpty)
            .join(' ');
        if (result.exitCode == 0) {
          add('PASS', executable, output.isEmpty ? 'available' : output);
        } else {
          // A shell reports a missing command by failing rather than by
          // refusing to start, so its output is the only account of what
          // actually went wrong.
          add(
            'FAIL',
            executable,
            output.isEmpty ? 'command exited ${result.exitCode}' : output,
          );
        }
      } on ProcessException catch (e) {
        add('FAIL', executable, e.message);
      } catch (e) {
        add('FAIL', executable, '$e');
      }
    }

    if (fix) {
      // The last activation owns the shared active-instance link.
      final ConsumerProfile activeConsumer = _activeConsumer;
      for (final ConsumerProfile profile in <ConsumerProfile>[
        ...ConsumerProfile.values.where(
          (ConsumerProfile profile) => profile != activeConsumer,
        ),
        activeConsumer,
      ]) {
        consumerService.ensureConsumerDirs(profile);
        final active = _currentInstance(profile);
        if (active != null && _instanceExists(profile, active)) {
          _instanceActivate(profile, active);
        }
      }
    }

    final root = Directory(context.rootDir);
    add(root.existsSync() ? 'PASS' : 'FAIL', 'workspace root', context.rootDir);

    final marker = File(
      p.join(context.rootDir, '.multiplexor', 'workspace.yaml'),
    );
    add(
      marker.existsSync() ? 'PASS' : 'WARN',
      'workspace marker',
      marker.existsSync() ? marker.path : 'missing .multiplexor/workspace.yaml',
    );

    final stateDir = Directory(p.join(context.rootDir, '.manager-state'));
    add(
      stateDir.existsSync() ? 'PASS' : 'FAIL',
      'manager state',
      stateDir.path,
    );

    final activeProfile = _activeConsumer;
    add('PASS', 'active consumer', activeProfile.shortName);
    final consumerRoot = Directory(_consumerRoot(activeProfile));
    add(
      consumerRoot.existsSync() ? 'PASS' : 'FAIL',
      'consumer root',
      consumerRoot.path,
    );

    for (final profile in ConsumerProfile.values) {
      final instances = Directory(_instancesDir(profile));
      add(
        instances.existsSync() ? 'PASS' : 'WARN',
        '${profile.shortName} instances',
        instances.path,
      );
      final current = _currentInstance(profile);
      if (current != null && current.isNotEmpty) {
        add(
          _instanceExists(profile, current) ? 'PASS' : 'FAIL',
          '${profile.shortName} active instance',
          current,
        );
      }
    }

    await requireTool('dart', const <String>['--version']);
    await requireTool('java', const <String>['-version']);
    await requireTool('git', const <String>['--version']);
    if (!Platform.isWindows) {
      await requireTool('tmux', const <String>['-V']);
    }
    await requireTool('node', const <String>['--version']);
    await requireTool('npm', const <String>['--version']);
    final GameplayTestService gameplayHarness = GameplayTestService(
      context: context,
    );
    add(
      gameplayHarness.installed ? 'PASS' : 'FAIL',
      'Mineflayer harness',
      gameplayHarness.installed
          ? gameplayHarness.harnessDirectory
          : 'not installed; run gameplay setup',
    );

    final seenPorts = <int, String>{};
    for (final profile in ConsumerProfile.values) {
      for (final instance in _instanceNames(profile)) {
        final sourceFile = File(
          p.join(_instanceDir(profile, instance), '.server-source'),
        );
        add(
          sourceFile.existsSync() ? 'PASS' : 'WARN',
          '${profile.shortName}/$instance source metadata',
          sourceFile.existsSync() ? sourceFile.path : 'missing .server-source',
        );

        final port = _instanceGetServerPort(profile, instance);
        final owner = seenPorts[port];
        if (owner == null) {
          seenPorts[port] = '${profile.shortName}/$instance';
        } else {
          add(
            'WARN',
            'duplicate configured port',
            '$port used by $owner and ${profile.shortName}/$instance',
          );
        }

        if (await _runtimeRunning(profile, instance) &&
            await _runtimeSocketPortInUse(port)) {
          add('PASS', '${profile.shortName}/$instance port', '$port is bound');
        }
      }
    }

    final rootActiveLink = _rootActiveInstanceLink();
    if (_isLink(rootActiveLink)) {
      final target = _resolveLinkTargetAbsolute(rootActiveLink);
      add(
        target != null && Directory(target).existsSync() ? 'PASS' : 'WARN',
        'root active-instance link',
        target ?? 'unresolved',
        fixable: ConsumerProfile.values.any((ConsumerProfile profile) {
          final String? active = _currentInstance(profile);
          return active != null && _instanceExists(profile, active);
        }),
      );
    }

    if (json) {
      io.write(
        jsonEncode(<String, dynamic>{
          'root': context.rootDir,
          'active_consumer': activeProfile.shortName,
          'checks': checks
              .map(
                (check) => <String, Object>{
                  'level': check.level,
                  'name': check.name,
                  'detail': check.detail,
                  'fixable': check.fixable,
                },
              )
              .toList(growable: false),
        }),
      );
    } else {
      io.write('Multiplexor doctor');
      io.write('workspace: ${context.rootDir}');
      io.write('consumer:  ${activeProfile.shortName}');
      io.write('');
      for (final check in checks) {
        io.write('[${check.level}] ${check.name}: ${check.detail}');
      }
    }

    return checks.any((check) => check.level == 'FAIL') ? 1 : 0;
  }

  Future<int> _dispatchContent(List<String> args, _NativeIoBuffer io) async {
    final sub = args.isEmpty ? 'list' : args.first;
    final rest = args.isEmpty ? const <String>[] : args.sublist(1);
    final profile = _activeConsumer;

    switch (sub) {
      case 'search':
        final parsed = _parseFlexibleArgs(rest);
        final query = parsed.positionals.join(' ').trim();
        if (query.isEmpty) {
          throw _NativeCommandException('Usage: content search <query>', 2);
        }
        await _contentSearch(profile, query, io);
        return 0;
      case 'install':
        final parsed = _parseFlexibleArgs(
          rest,
          booleanFlags: const <String>{'sync'},
        );
        if (parsed.positionals.length != 1) {
          throw _NativeCommandException(
            'Usage: content install <modrinth-slug|url> [--mc <version>] [--loader <loader>] [--name <alias>] [--sync]',
            2,
          );
        }
        final input = parsed.positionals.first;
        if (_looksLikeUrl(input) || parsed.option('source') == 'url') {
          await _contentInstallUrl(profile, input, parsed, io);
        } else {
          await _contentInstallModrinth(profile, input, parsed, io);
        }
        if (parsed.flag('sync')) {
          await _contentSync(profile, null, all: true, clean: false, io: io);
        }
        return 0;
      case 'list':
        _contentList(profile, io);
        return 0;
      case 'remove':
        final parsed = _parseFlexibleArgs(rest);
        if (parsed.positionals.length != 1) {
          throw _NativeCommandException('Usage: content remove <name>', 2);
        }
        await _contentRemove(profile, parsed.positionals.first, io);
        return 0;
      case 'update':
        final parsed = _parseFlexibleArgs(
          rest,
          booleanFlags: const <String>{'all', 'sync'},
        );
        if (parsed.positionals.length > 1) {
          throw _NativeCommandException(
            'Usage: content update [name|--all] [--sync]',
            2,
          );
        }
        await _contentUpdate(
          profile,
          parsed.flag('all') || parsed.positionals.isEmpty
              ? null
              : parsed.positionals.first,
          io,
        );
        if (parsed.flag('sync')) {
          await _contentSync(profile, null, all: true, clean: false, io: io);
        }
        return 0;
      case 'sync':
        final parsed = _parseFlexibleArgs(
          rest,
          booleanFlags: const <String>{'all', 'clean'},
        );
        if (parsed.positionals.length > 1) {
          throw _NativeCommandException(
            'Usage: content sync [instance|--all] [--clean]',
            2,
          );
        }
        await _contentSync(
          profile,
          parsed.positionals.isEmpty ? null : parsed.positionals.first,
          all: parsed.flag('all'),
          clean: parsed.flag('clean'),
          io: io,
        );
        return 0;
      default:
        throw _NativeCommandException(
          'Usage: content <search|install|list|update|remove|sync> ...',
          2,
        );
    }
  }

  _FlexibleArgs _parseFlexibleArgs(
    List<String> args, {
    Set<String> booleanFlags = const <String>{},
  }) {
    final options = <String, String>{};
    final flags = <String, bool>{};
    final positionals = <String>[];

    for (var i = 0; i < args.length; i++) {
      final token = args[i];
      if (!token.startsWith('--')) {
        positionals.add(token);
        continue;
      }

      final raw = token.substring(2);
      if (raw.contains('=')) {
        final eq = raw.indexOf('=');
        final key = raw.substring(0, eq);
        final value = raw.substring(eq + 1);
        if (booleanFlags.contains(key)) {
          flags[key] = _parseFlagValue(value);
        } else {
          options[key] = value;
        }
        continue;
      }

      if (booleanFlags.contains(raw)) {
        flags[raw] = true;
        continue;
      }

      if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
        options[raw] = args[i + 1];
        i++;
      } else {
        flags[raw] = true;
      }
    }

    return _FlexibleArgs(
      options: options,
      flags: flags,
      positionals: positionals,
    );
  }

  bool _parseFlagValue(String value) {
    final normalized = value.trim().toLowerCase();
    return normalized != 'false' &&
        normalized != '0' &&
        normalized != 'no' &&
        normalized != 'off';
  }

  String _timestampId() {
    final now = DateTime.now().toUtc();
    String two(int value) => value.toString().padLeft(2, '0');
    String three(int value) => value.toString().padLeft(3, '0');
    return '${now.year}${two(now.month)}${two(now.day)}T'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}'
        '${three(now.millisecond)}Z';
  }

  String _sanitizeSimpleName(String value, {String fallback = 'item'}) {
    final sanitized = value
        .trim()
        .replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-')
        .replaceAll(RegExp(r'-+'), '-')
        .replaceAll(RegExp(r'^[-.]+|[-.]+$'), '');
    return sanitized.isEmpty ? fallback : sanitized;
  }

  String _validateSimpleName(String value, {required String label}) {
    final name = value.trim();
    if (name.isEmpty || name != _sanitizeSimpleName(name)) {
      throw _NativeCommandException(
        '$label name must contain only letters, numbers, dot, underscore, or dash',
        2,
      );
    }
    if (Platform.isWindows && _isWindowsReservedFileName(name)) {
      throw _NativeCommandException(
        '$label name is reserved by Windows: $name',
        2,
      );
    }
    return name;
  }

  bool _isWindowsReservedFileName(String value) {
    final String stem = value.split('.').first.toUpperCase();
    return stem == 'CON' ||
        stem == 'PRN' ||
        stem == 'AUX' ||
        stem == 'NUL' ||
        RegExp(r'^COM[1-9]$').hasMatch(stem) ||
        RegExp(r'^LPT[1-9]$').hasMatch(stem);
  }

  String _uniqueInstanceName(ConsumerProfile profile, String base) {
    var candidate = _sanitizeSimpleName(base, fallback: 'instance');
    if (!_instanceExists(profile, candidate)) {
      return candidate;
    }
    for (var i = 2; i < 1000; i++) {
      final next = '$candidate-$i';
      if (!_instanceExists(profile, next)) {
        return next;
      }
    }
    throw _NativeCommandException('Could not find a free instance name', 1);
  }

  Future<int> _findAvailableServerPort(
    ConsumerProfile profile,
    String instance, {
    Set<int> avoidPorts = const <int>{},
  }) async {
    final configured = <int>{...avoidPorts};
    for (final candidateProfile in ConsumerProfile.values) {
      for (final other in _instanceNames(candidateProfile)) {
        if (candidateProfile == profile && other == instance) {
          continue;
        }
        configured.add(_instanceGetServerPort(candidateProfile, other));
      }
    }

    for (var port = 25565; port <= 65535; port++) {
      if (configured.contains(port)) {
        continue;
      }
      if (!await _runtimeSocketPortInUse(port)) {
        return port;
      }
    }
    throw _NativeCommandException('No available port found in 25565-65535', 2);
  }

  Future<MinecraftPingResult?> _awaitMinecraftPing(
    ConsumerProfile profile,
    String instance, {
    required Duration timeout,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      final host = _instanceGetServerIp(profile, instance);
      final port = _instanceGetServerPort(profile, instance);
      final ping = await pingMinecraftServer(
        host == '0.0.0.0' ? '127.0.0.1' : host,
        port,
        timeout: const Duration(milliseconds: 1200),
      );
      if (ping != null) {
        return ping;
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    return null;
  }

  String _contentManifestFile(ConsumerProfile profile) {
    return p.join(_stateDir(profile), 'content-lock.yaml');
  }

  ContentStore _contentStore(ConsumerProfile profile, AddonResolver resolver) =>
      ContentStore(
        dropinsPath: _dropinsSource(profile, mods: !_isPluginConsumer(profile)),
        manifestPath: _contentManifestFile(profile),
        consumer: profile.shortName,
        resolver: resolver,
      );

  Future<T> _withContentStore<T>(
    ConsumerProfile profile,
    Future<T> Function(ContentStore) operation,
  ) async {
    final AddonResolver resolver =
        contentResolverFactory?.call(context.rootDir) ??
        AddonResolver(context.rootDir);
    try {
      return await operation(_contentStore(profile, resolver));
    } finally {
      resolver.close();
    }
  }

  Future<void> _contentSearch(
    ConsumerProfile profile,
    String query,
    _NativeIoBuffer io,
  ) async {
    final facets = <List<String>>[
      <String>['project_type:${_contentProjectType(profile)}'],
    ];
    final uri = Uri.https('api.modrinth.com', '/v2/search', <String, String>{
      'query': query,
      'limit': '10',
      'facets': jsonEncode(facets),
    });
    final payload = await _httpGetJsonObject(uri.toString());
    final hits = payload['hits'];
    if (hits is! List || hits.isEmpty) {
      io.write('(none)');
      return;
    }
    for (final raw in hits) {
      if (raw is! Map) {
        continue;
      }
      final title = raw['title']?.toString() ?? 'Untitled';
      final slug =
          raw['slug']?.toString() ?? raw['project_id']?.toString() ?? '-';
      final downloads = raw['downloads']?.toString() ?? '0';
      final versions = raw['versions'] is List
          ? (raw['versions'] as List).take(4).join(',')
          : '';
      io.write(
        '$slug  $title  downloads=$downloads${versions.isEmpty ? '' : '  versions=$versions'}',
      );
    }
  }

  String _contentProjectType(ConsumerProfile profile) {
    return _isPluginConsumer(profile) ? 'plugin' : 'mod';
  }

  bool _looksLikeUrl(String value) {
    final uri = Uri.tryParse(value);
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
  }

  Future<void> _contentInstallUrl(
    ConsumerProfile profile,
    String url,
    _FlexibleArgs parsed,
    _NativeIoBuffer io,
  ) async {
    final Uri uri = Uri.parse(url);
    final String name = _sanitizeSimpleName(
      parsed.option('name') ?? p.basenameWithoutExtension(uri.path),
      fallback: 'content',
    );
    final String fileName = _sanitizeJarFileName(
      parsed.option('file') ?? p.basename(uri.path),
      fallback: '$name.jar',
    );
    await _withContentStore(
      profile,
      (ContentStore store) =>
          store.installUrl(url: url, name: name, fileName: fileName),
    );
    io.write('[OK] Installed content: $name -> $fileName');
  }

  Future<void> _contentInstallModrinth(
    ConsumerProfile profile,
    String slug,
    _FlexibleArgs parsed,
    _NativeIoBuffer io,
  ) async {
    final String name = _sanitizeSimpleName(
      parsed.option('name') ?? slug,
      fallback: slug,
    );
    final String minecraft = await _contentMinecraftVersion(profile, parsed);
    final String loader = _contentLoader(profile, parsed);
    await _withContentStore(
      profile,
      (ContentStore store) => store.installModrinth(
        slug: slug,
        name: name,
        minecraft: minecraft,
        loader: loader,
      ),
    );
    io.write('[OK] Installed $name for $loader Minecraft $minecraft');
  }

  Future<String> _contentMinecraftVersion(
    ConsumerProfile profile,
    _FlexibleArgs parsed,
  ) async {
    final explicit = parsed.option('mc')?.trim();
    if (explicit != null && explicit.isNotEmpty) {
      return explicit;
    }
    final current = _currentInstance(profile);
    if (current != null && _instanceExists(profile, current)) {
      final source = _serverSource(profile, current);
      final mc = source['mc']?.trim();
      if (mc != null && mc.isNotEmpty) {
        return mc;
      }
    }
    throw _NativeCommandException(
      'Use --mc <version> to select content compatibility',
      2,
    );
  }

  String _contentLoader(ConsumerProfile profile, _FlexibleArgs parsed) {
    final explicit = parsed.option('loader')?.trim().toLowerCase();
    if (explicit != null && explicit.isNotEmpty) {
      return explicit;
    }
    if (!_isPluginConsumer(profile)) {
      return profile.shortName;
    }
    final current = _currentInstance(profile);
    if (current != null && _instanceExists(profile, current)) {
      final type = _instanceSourceType(profile, current);
      if (type == 'paper' ||
          type == 'purpur' ||
          type == 'folia' ||
          type == 'canvas' ||
          type == 'leaf' ||
          type == 'spigot') {
        return type;
      }
    }
    return 'paper';
  }

  String _sanitizeJarFileName(String value, {required String fallback}) {
    var name = p.basename(value.trim());
    if (name.isEmpty || name == '.' || name == '..') {
      name = fallback;
    }
    name = name.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-');
    if (!name.toLowerCase().endsWith('.jar')) {
      name = '$name.jar';
    }
    return name;
  }

  void _contentList(ConsumerProfile profile, _NativeIoBuffer io) {
    final AddonResolver resolver = AddonResolver(context.rootDir);
    try {
      final List<Map<String, Object?>> entries = _contentStore(
        profile,
        resolver,
      ).read();
      if (entries.isEmpty) {
        io.write('(none)');
        return;
      }
      for (final Map<String, Object?> entry in entries) {
        io.write(
          '${entry['name']}  ${entry['source']}  ${entry['version_number'] ?? entry['url']}  ${entry['file']}',
        );
      }
    } finally {
      resolver.close();
    }
  }

  Future<void> _contentRemove(
    ConsumerProfile profile,
    String name,
    _NativeIoBuffer io,
  ) async {
    await _withContentStore(
      profile,
      (ContentStore store) => store.remove(name),
    );
    io.write('[OK] Removed content: $name');
  }

  Future<void> _contentUpdate(
    ConsumerProfile profile,
    String? target,
    _NativeIoBuffer io,
  ) async {
    await _withContentStore(
      profile,
      (ContentStore store) => store.update(target),
    );
    io.write('[OK] Updated content: ${target ?? 'all'}');
  }

  Future<void> _contentSync(
    ConsumerProfile profile,
    String? target, {
    required bool all,
    required bool clean,
    required _NativeIoBuffer io,
  }) {
    final instances = all
        ? _instanceNames(profile)
        : <String>[target ?? _currentInstance(profile) ?? ''];
    if (instances.isEmpty || instances.first.isEmpty) {
      throw _NativeCommandException('No active instance set', 2);
    }
    for (final instance in instances) {
      final report = _pluginsSyncInstance(
        profile,
        instance,
        clean: clean,
        sourceModsOverride: !_isPluginConsumer(profile),
        strict: true,
        preserveLocalChanges: false,
      );
      io.write('[SYNC] $instance copied ${report.copiedJars.length} jar(s)');
    }
    return Future<void>.value();
  }

  Future<int> _pluginsWatchStart(
    ConsumerProfile profile,
    _NativeIoBuffer io, {
    required bool mods,
  }) async {
    final logFilePath = _pluginsWatchLogFile(profile, mods: mods);
    final commandName = mods ? 'mods' : 'plugins';
    final session = _pluginsWatchSessionName(profile, mods: mods);

    if (Platform.isWindows) {
      final String pidFilePath = _pluginsWatchPidFile(profile, mods: mods);
      final int? existingPid = _readPid(pidFilePath);
      if (existingPid != null && await _windowsWatcherOwned(profile, mods)) {
        io.write(
          '[WARN] ${mods ? 'Mods' : 'Plugins'} watcher already running '
          '(pid $existingPid)',
        );
        return 0;
      }
      File(pidFilePath).deleteSyncSafe();
      File(_pluginsWatchTokenFile(profile, mods: mods)).deleteSyncSafe();
      File(_pluginsWatchOwnerFile(profile, mods: mods)).deleteSyncSafe();
      File(logFilePath).createSync(recursive: true);
      final String ownerToken = _newPinSalt();
      final _SelfInvocation invocation = _selfInvocation(
        profile: profile,
        args: <String>[commandName, 'watch-daemon', ownerToken],
      );
      final int started = await startDetached(
        invocation.executable,
        invocation.arguments,
        workingDirectory: context.rootDir,
      );
      File(_pluginsWatchTokenFile(profile, mods: mods))
        ..createSync(recursive: true)
        ..writeAsStringSync('$ownerToken\n');
      for (var attempt = 0; attempt < 30; attempt++) {
        final int? daemonPid = _readPid(pidFilePath);
        if (daemonPid != null && await _windowsWatcherOwned(profile, mods)) {
          io.write('[OK] ${mods ? 'Mods' : 'Plugins'} watcher started');
          io.write('[INFO] pid: $daemonPid');
          io.write('[INFO] source: ${_dropinsSource(profile, mods: mods)}');
          return 0;
        }
        if (!await _pidRunning(started)) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      throw _NativeCommandException(
        'Failed to start ${mods ? 'mods' : 'plugins'} watcher',
        1,
      );
    }

    if (!await _tmuxInstalled()) {
      throw _NativeCommandException(
        'tmux is required for watcher start/stop/status. Install tmux and retry.',
        2,
      );
    }

    if (await _tmuxSessionExists(session)) {
      io.write(
        '[WARN] ${mods ? 'Mods' : 'Plugins'} watcher already running (session $session)',
      );
      io.write('[INFO] Log: $logFilePath');
      return 0;
    }

    File(logFilePath).createSync(recursive: true);
    final daemonCommand = _selfInvocationCommand(
      profile: profile,
      args: <String>[commandName, 'watch-daemon'],
    );
    final String daemonShellCommand =
        'cd ${_shellQuote(context.rootDir)} && $daemonCommand >> ${_shellQuote(logFilePath)} 2>&1';

    final result = await _runProcess('tmux', <String>[
      'new-session',
      '-d',
      '-s',
      session,
      'sh -lc ${_shellQuote(daemonShellCommand)}',
    ]);
    _tmuxInvalidate();
    if (result.exitCode != 0) {
      throw _NativeCommandException(
        'Failed to start ${mods ? 'mods' : 'plugins'} watcher: ${result.stderr}',
        1,
      );
    }

    var alive = false;
    for (var i = 0; i < 20; i++) {
      if (await _tmuxSessionExists(session)) {
        alive = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (!alive) {
      throw _NativeCommandException(
        'Watcher failed to stay running (session did not persist)',
        1,
      );
    }

    io.write('[OK] ${mods ? 'Mods' : 'Plugins'} watcher started');
    io.write('[INFO] tmux session: $session');
    io.write('[INFO] Log: $logFilePath');
    return 0;
  }

  Future<int> _pluginsWatchStop(
    ConsumerProfile profile,
    _NativeIoBuffer io, {
    required bool mods,
  }) async {
    final session = _pluginsWatchSessionName(profile, mods: mods);
    if (Platform.isWindows) {
      final String pidFilePath = _pluginsWatchPidFile(profile, mods: mods);
      final int? daemonPid = _readPid(pidFilePath);
      if (daemonPid == null) {
        File(pidFilePath).deleteSyncSafe();
        File(_pluginsWatchTokenFile(profile, mods: mods)).deleteSyncSafe();
        File(_pluginsWatchOwnerFile(profile, mods: mods)).deleteSyncSafe();
        io.write('[WARN] ${mods ? 'Mods' : 'Plugins'} watcher is not running');
        return 0;
      }
      if (!await _windowsWatcherOwned(profile, mods)) {
        throw _NativeCommandException(
          'Refusing to stop unverified Windows watcher pid $daemonPid. '
          'The ownership files were preserved for inspection.',
          1,
        );
      }
      if (!await _killWindowsProcessTree(daemonPid)) {
        throw _NativeCommandException(
          'Failed to stop Windows watcher pid $daemonPid. '
          'The ownership files were preserved for retry.',
          1,
        );
      }
      File(pidFilePath).deleteSyncSafe();
      File(_pluginsWatchTokenFile(profile, mods: mods)).deleteSyncSafe();
      File(_pluginsWatchOwnerFile(profile, mods: mods)).deleteSyncSafe();
      io.write('[OK] ${mods ? 'Mods' : 'Plugins'} watcher stopped');
      return 0;
    }
    if (!await _tmuxSessionExists(session)) {
      io.write('[WARN] ${mods ? 'Mods' : 'Plugins'} watcher is not running');
      return 0;
    }

    final result = await _runProcess('tmux', <String>[
      'kill-session',
      '-t',
      _tmuxTarget(session),
    ]);
    _tmuxInvalidate();
    if (result.exitCode != 0) {
      throw _NativeCommandException(
        'Failed to stop watcher session $session: ${result.stderr}',
        1,
      );
    }

    io.write('[OK] ${mods ? 'Mods' : 'Plugins'} watcher stopped');
    return 0;
  }

  Future<int> _pluginsWatchStatus(
    ConsumerProfile profile,
    _NativeIoBuffer io, {
    required bool mods,
  }) async {
    final logFilePath = _pluginsWatchLogFile(profile, mods: mods);
    final source = _dropinsSource(profile, mods: mods);
    final session = _pluginsWatchSessionName(profile, mods: mods);
    final int? daemonPid = Platform.isWindows
        ? _readPid(_pluginsWatchPidFile(profile, mods: mods))
        : null;
    final bool running = Platform.isWindows
        ? daemonPid != null && await _windowsWatcherOwned(profile, mods)
        : await _tmuxSessionExists(session);

    io.write('watch:   ${running ? 'running' : 'stopped'}');
    if (Platform.isWindows) {
      io.write('pid:     ${running ? daemonPid : 'none'}');
    } else {
      io.write('session: ${running ? session : 'none'}');
    }
    io.write('source:  $source');
    io.write('log:     $logFilePath');
    return 0;
  }

  Future<int> _pluginsWatchDaemon(
    ConsumerProfile profile,
    _NativeIoBuffer io, {
    required bool mods,
    String? ownerToken,
  }) async {
    final _NativeIoBuffer daemonIo = Platform.isWindows
        ? _NativeIoBuffer(
            stream: false,
            logFile: File(_pluginsWatchLogFile(profile, mods: mods)),
          )
        : io;
    final pidFilePath = _pluginsWatchPidFile(profile, mods: mods);
    Timer? ownerHeartbeat;
    if (Platform.isWindows) {
      if (ownerToken == null ||
          !RegExp(r'^[0-9a-f]{32,128}$').hasMatch(ownerToken)) {
        throw _NativeCommandException('Invalid Windows watcher owner token', 2);
      }
      final File tokenFile = File(_pluginsWatchTokenFile(profile, mods: mods));
      for (var attempt = 0; attempt < 40; attempt++) {
        if (tokenFile.existsSync() &&
            tokenFile.readAsStringSync().trim() == ownerToken) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (!tokenFile.existsSync() ||
          tokenFile.readAsStringSync().trim() != ownerToken) {
        throw _NativeCommandException(
          'Windows watcher ownership handshake failed',
          1,
        );
      }
      final File ownerFile = File(_pluginsWatchOwnerFile(profile, mods: mods));
      _writeWindowsOwnerHeartbeat(ownerFile, ownerToken);
      ownerHeartbeat = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _writeWindowsOwnerHeartbeat(ownerFile, ownerToken),
      );
    }
    File(pidFilePath)
      ..createSync(recursive: true)
      ..writeAsStringSync('$pid\n');

    final source = _dropinsSource(profile, mods: mods);
    final sourceDir = Directory(source)..createSync(recursive: true);
    final String sourceKind = mods ? 'mods' : 'plugins';
    daemonIo.write(
      '[INFO] ${mods ? 'Mods' : 'Plugins'} watcher daemon started (pid $pid)',
    );
    daemonIo.write('[INFO] Watching: $source');

    Future<void> syncAll() async {
      final List<({ConsumerProfile profile, String instance})> subscribers =
          _dropinSubscribers(profile, sourceKind);
      if (subscribers.isEmpty) {
        daemonIo.write('[INFO] No instances available for watcher sync');
        return;
      }

      for (final ({ConsumerProfile profile, String instance}) subscriber
          in subscribers) {
        final ConsumerProfile targetProfile = subscriber.profile;
        final String instance = subscriber.instance;
        final String targetLabel = targetProfile == profile
            ? instance
            : '${targetProfile.shortName}/$instance';
        try {
          final _DropinSyncReport report = _syncDropinSourceToInstance(
            targetProfile: targetProfile,
            instance: instance,
            sourceProfile: profile,
            sourceKind: sourceKind,
            clean: false,
            strict: false,
            preserveLocalChanges: true,
          );
          if (report.copiedJars.isNotEmpty) {
            daemonIo.write(
              '[SYNC] $targetLabel copied ${report.copiedJars.length} jar(s): ${report.copiedJars.join(', ')}',
            );
            await _announceDropinSync(
              targetProfile,
              instance,
              report.copiedJars.length,
            );
          }
          if (report.failedJars.isNotEmpty) {
            for (final failed in report.failedJars) {
              daemonIo.error(
                '[WARN] Watch sync failed for $targetLabel: $failed',
              );
            }
          }
          if (report.preservedJars.isNotEmpty) {
            daemonIo.error(
              '[WARN] Watch sync preserved local jar(s) in $targetLabel: ${report.preservedJars.join(', ')}',
            );
            daemonIo.error(
              '[WARN] Run drop-in sync for $targetLabel to replace them from the tracked source.',
            );
          }
        } catch (e, st) {
          daemonIo.error('[WARN] Watch sync failed for $targetLabel: $e');
          if (context.verbose) {
            daemonIo.error('$st');
          }
        }
      }
    }

    Future<void> syncChangedJar(String sourceJarPath) async {
      final List<({ConsumerProfile profile, String instance})> subscribers =
          _dropinSubscribers(profile, sourceKind);
      if (subscribers.isEmpty) {
        return;
      }

      for (final ({ConsumerProfile profile, String instance}) subscriber
          in subscribers) {
        final ConsumerProfile targetProfile = subscriber.profile;
        final String instance = subscriber.instance;
        final String targetLabel = targetProfile == profile
            ? instance
            : '${targetProfile.shortName}/$instance';
        try {
          final _DropinSyncReport report = _syncOneDropinJarToInstance(
            targetProfile: targetProfile,
            instance: instance,
            sourceProfile: profile,
            sourceKind: sourceKind,
            sourceJarPath: sourceJarPath,
            strict: false,
            preserveLocalChanges: true,
          );
          if (report.copiedJars.isNotEmpty) {
            daemonIo.write(
              '[SYNC] $targetLabel copied ${report.copiedJars.join(', ')}',
            );
            await _announceDropinSync(
              targetProfile,
              instance,
              report.copiedJars.length,
            );
          }
          if (report.failedJars.isNotEmpty) {
            for (final failed in report.failedJars) {
              daemonIo.error(
                '[WARN] Watch sync failed for $targetLabel: $failed',
              );
            }
          }
          if (report.preservedJars.isNotEmpty) {
            daemonIo.error(
              '[WARN] Watch sync preserved local jar(s) in $targetLabel: ${report.preservedJars.join(', ')}',
            );
            daemonIo.error(
              '[WARN] Run drop-in sync for $targetLabel to replace them from the tracked source.',
            );
          }
        } catch (e, st) {
          daemonIo.error('[WARN] Watch sync failed for $targetLabel: $e');
          if (context.verbose) {
            daemonIo.error('$st');
          }
        }
      }
    }

    await syncAll();

    final lastSyncedFingerprintByPath = <String, String>{};
    for (final entity in sourceDir.listSync(recursive: false)) {
      if (entity is! File) {
        continue;
      }
      final path = p.normalize(entity.path);
      if (!path.toLowerCase().endsWith('.jar')) {
        continue;
      }
      final stat = entity.statSync();
      lastSyncedFingerprintByPath[path] =
          '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
    }

    var syncing = false;
    final pendingJarPaths = <String>{};
    final changedJarPaths = <String>{};
    Timer? debounce;
    String? jarFingerprint(String path) {
      final file = File(path);
      if (!file.existsSync()) {
        return null;
      }
      final stat = file.statSync();
      if (stat.type != FileSystemEntityType.file) {
        return null;
      }
      return '${stat.size}:${stat.modified.microsecondsSinceEpoch}';
    }

    Future<void> requestSync({Iterable<String>? jarPaths}) async {
      if (jarPaths != null) {
        for (final path in jarPaths) {
          final normalized = p.normalize(path.trim());
          if (normalized.isEmpty) {
            continue;
          }
          pendingJarPaths.add(normalized);
        }
      }
      if (syncing) {
        return;
      }

      syncing = true;
      try {
        while (pendingJarPaths.isNotEmpty) {
          final jarBatch = pendingJarPaths.toList(growable: false);
          pendingJarPaths.clear();

          for (final path in jarBatch) {
            final currentFingerprint = jarFingerprint(path);
            if (currentFingerprint == null) {
              continue;
            }
            final previousFingerprint = lastSyncedFingerprintByPath[path];
            if (previousFingerprint == currentFingerprint) {
              continue;
            }
            await syncChangedJar(path);
            final afterFingerprint = jarFingerprint(path);
            if (afterFingerprint != null) {
              lastSyncedFingerprintByPath[path] = afterFingerprint;
            }
          }
        }
      } finally {
        syncing = false;
      }
    }

    final stop = Completer<void>();
    void requestStop() {
      if (!stop.isCompleted) {
        stop.complete();
      }
    }

    final watchSub = sourceDir.watch(recursive: false).listen((event) {
      if (event.isDirectory) {
        return;
      }
      final path = p.normalize(event.path);
      if (!path.toLowerCase().endsWith('.jar')) {
        return;
      }
      if (event.type == FileSystemEvent.delete) {
        return;
      }
      changedJarPaths.add(path);
      debounce?.cancel();
      debounce = Timer(const Duration(milliseconds: 350), () {
        final batch = changedJarPaths.toList(growable: false);
        changedJarPaths.clear();
        unawaited(requestSync(jarPaths: batch));
      });
    });

    StreamSubscription<ProcessSignal>? sigintSub;
    StreamSubscription<ProcessSignal>? sigtermSub;
    StreamSubscription<ProcessSignal>? sighupSub;
    if (!Platform.isWindows) {
      sigintSub = ProcessSignal.sigint.watch().listen((_) => requestStop());
      sigtermSub = ProcessSignal.sigterm.watch().listen((_) => requestStop());
      sighupSub = ProcessSignal.sighup.watch().listen((_) => requestStop());
    }

    await stop.future;

    debounce?.cancel();
    await watchSub.cancel();
    await sigintSub?.cancel();
    await sigtermSub?.cancel();
    await sighupSub?.cancel();
    ownerHeartbeat?.cancel();
    File(pidFilePath).deleteSyncSafe();
    File(_pluginsWatchOwnerFile(profile, mods: mods)).deleteSyncSafe();
    daemonIo.write(
      '[INFO] ${mods ? 'Mods' : 'Plugins'} watcher daemon stopped',
    );
    return 0;
  }

  Future<void> _buildTestLatest(
    ConsumerProfile profile,
    Map<String, String> options,
    _NativeIoBuffer io,
  ) async {
    // spigot is always included: it only reaches BuildTools when its upstream
    // Jenkins build is newer than the cached jar, so covering it costs nothing
    // on the common path. `--spigot-mc` pins it to a version of its own,
    // because spigot lags the other platforms on a fresh Minecraft release.
    final targets = <String>[
      'paper',
      'purpur',
      'folia',
      'canvas',
      'leaf',
      'spigot',
    ];
    final String? spigotMc = options['spigot-mc']?.trim();
    io.inlineProgress = false;
    final List<String?> results = await boundedMap<String, String?>(targets, (
      String type,
    ) async {
      final bool pinned =
          type == 'spigot' && spigotMc != null && spigotMc.isNotEmpty;
      try {
        await _buildTarget(
          profile,
          type,
          pinned ? <String, String>{'mc': spigotMc} : const <String, String>{},
          io,
        );
        return null;
      } catch (error) {
        return '$type: $error';
      }
    });
    final List<String> failures = results.whereType<String>().toList(
      growable: false,
    );

    if (failures.isNotEmpty) {
      throw _NativeCommandException(
        'test-latest completed with failures:\n${failures.join('\n')}',
        1,
      );
    }
  }

  Future<String> _buildTarget(
    ConsumerProfile profile,
    String type,
    Map<String, String> options,
    _NativeIoBuffer io,
  ) async {
    final normalized = type.toLowerCase();
    final requestedMc = options['mc']?.trim();
    if (requestedMc != null && requestedMc.isNotEmpty) {
      return _buildTargetVersion(profile, normalized, requestedMc, options, io);
    }

    final latest = await _resolveLatestMcVersion(normalized);
    try {
      return await _buildTargetVersion(
        profile,
        normalized,
        latest,
        options,
        io,
      );
    } on _NativeCommandException catch (firstFailure) {
      // BuildTools compiles are minutes long and fail for reasons a different
      // Minecraft version will not fix, so only downloaded platforms retry.
      if (BuildCachePolicy.expensiveRebuild.contains(normalized)) {
        rethrow;
      }

      final fallbacks = buildVersionCandidates(
        latest: latest,
        supported: await _buildSupportedVersions(normalized),
      ).skip(1).toList(growable: false);
      if (fallbacks.isEmpty) {
        rethrow;
      }

      final failures = <String>['mc=$latest: ${firstFailure.message}'];
      var attempted = latest;
      for (final fallback in fallbacks) {
        io.error(
          '[WARN] No $normalized build for mc=$attempted; '
          'trying mc=$fallback instead',
        );
        attempted = fallback;
        try {
          return await _buildTargetVersion(
            profile,
            normalized,
            fallback,
            options,
            io,
          );
        } on _NativeCommandException catch (e) {
          failures.add('mc=$fallback: ${e.message}');
        }
      }

      throw _NativeCommandException(
        'No downloadable $normalized build found:\n${failures.join('\n')}',
        1,
      );
    }
  }

  Future<String> _buildTargetVersion(
    ConsumerProfile profile,
    String normalized,
    String mc,
    Map<String, String> options,
    _NativeIoBuffer io,
  ) async {
    final String jar = await _buildTargetJar(
      profile,
      normalized,
      mc,
      options,
      io,
    );
    _pruneBuilds(profile, normalized, io);
    return jar;
  }

  Future<String> _buildTargetJar(
    ConsumerProfile profile,
    String normalized,
    String mc,
    Map<String, String> options,
    _NativeIoBuffer io,
  ) async {
    if (normalized == 'spigot') {
      return _buildWithBuildTools(
        profile,
        mc,
        io,
        force: options['force'] == 'true',
      );
    }
    final jar = await _downloadServerJar(
      _buildDir(profile, normalized),
      normalized,
      mc,
      options,
      io,
    );
    _registerBuiltJar(profile, normalized, jar);
    return jar;
  }

  InstalledServerSoftware? installedServerSoftware(
    ConsumerProfile profile,
    String instance,
  ) {
    final name = _validateSimpleName(instance, label: 'instance');
    final source = _serverSource(profile, name);
    final type = source['type'];
    if (type == null || !_allBuildTypes.contains(type)) return null;
    final jar = p.basename(source['installer'] ?? source['jar'] ?? '');
    final mc = inferServerMinecraftVersion(
      serverType: type,
      minecraft: source['mc'],
      jarPaths: [jar],
    );
    if (mc == null || !_isBuildLabel(mc)) return null;
    return (
      type: type,
      name: name,
      version: [mc, ?serverBuildLabel(type, mc, jar)].join(' '),
    );
  }

  String? serverType(ConsumerProfile profile, String instance) => _serverSource(
    profile,
    _validateSimpleName(instance, label: 'instance'),
  )['type']?.trim();

  DropinFolder dropins() {
    final ConsumerProfile profile = _activeConsumer;
    final String path = _dropinsSource(
      profile,
      mods: !_isPluginConsumer(profile),
    );
    return (
      path: path,
      jars:
          <String>[
            for (final File jar in _jarsIn(Directory(path)))
              p.basename(jar.path),
          ]..sort(
            (String left, String right) =>
                left.toLowerCase().compareTo(right.toLowerCase()),
          ),
    );
  }

  /// The picker asks the same resolver as a real download. No cache
  /// changes or server operations are performed during a version check.
  Future<BuildVersionCatalog> serverVersions(String type) async {
    if (!_allBuildTypes.contains(type)) {
      throw ArgumentError.value(type, 'type', 'Unknown server platform');
    }
    _ensureConsumerOwnsServerType(
      _activeConsumer,
      type,
      command: 'build $type',
    );
    final cache = _cachedServerBuilds(_activeConsumer, type);
    var versions = const <String>[];
    // Some publishers list their builds in the version index itself.
    final history = <String, List<String>>{};
    try {
      versions = await _resolveSupportedMcVersions(
        type,
        history: history,
      ).timeout(const Duration(seconds: 12));
      // A publisher may list a game release before a JAR exists. Do not
      // advertise a Mojang fallback or use a cached build as "latest".
      for (final mc in versions.reversed.take(3)) {
        try {
          final String name;
          var recent = const <String>[];
          if (type == 'spigot') {
            final number = await _resolveSpigotBuildNumber(
              mc,
            ).timeout(const Duration(seconds: 8));
            if (number == null) break;
            name = 'spigot-$mc-$number.jar';
          } else {
            final build = await _resolveServerDownload(type, mc, {
              if (type == 'neoforge' || type == 'forge')
                'loader': ?history[mc]?.firstOrNull,
            }).timeout(const Duration(seconds: 8));
            name = build.name;
            recent = history[mc] ?? build.recent;
            if (type == 'forge') {
              recent = await _recentForgeLoaders(mc, name, recent);
            }
          }
          return BuildVersionCatalog(
            type: type,
            supported: versions,
            latest: mc,
            cache: cache,
            latestJar: name,
            recentBuilds: recent.where(_isBuildLabel).take(6).toList(),
          );
        } on _NoServerBuild {
          versions = versions.where((version) => version != mc).toList();
        }
      }
    } on Exception {
      // Offline, rate-limited or malformed metadata. Preserve local choices.
    }
    return BuildVersionCatalog(
      type: type,
      supported: versions,
      latest: null,
      cache: cache,
    );
  }

  Future<String> _downloadServerJar(
    String directory,
    String normalized,
    String mc,
    Map<String, String> options,
    _NativeIoBuffer io,
  ) async {
    final build = await _resolveServerDownload(normalized, mc, options);
    final output = _serverDownloadPath(directory, build.name);
    await _downloadToFile(build.url, output, io: io);
    if (build.sha256 != null) {
      final file = File(output);
      if (file.lengthSync() == 0 || _sha256File(file) != build.sha256) {
        file.deleteSyncSafe();
        throw _NativeCommandException(
          '${build.name} failed SHA-256 verification',
          1,
        );
      }
    }
    io.write('[OK] Cached ${build.description}');
    io.write('[INFO] Jar: $output');
    return output;
  }

  Future<_ServerDownload> _resolveServerDownload(
    String type,
    String mc,
    Map<String, String> options,
  ) {
    final loader = options['loader']?.trim();
    return switch (type) {
      'paper' || 'folia' => _paperLikeDownload(type, mc),
      'purpur' => _purpurDownload(mc),
      'leaf' => _leafDownload(mc),
      'canvas' => _canvasDownload(mc),
      'fabric' => _fabricDownload(mc, loader, options['installer']?.trim()),
      'forge' => _forgeDownload(mc, loader),
      'mohist' => _mohistDownload(mc),
      'neoforge' => _neoForgeDownload(mc, loader),
      _ => throw _NativeCommandException('Unknown build target: $type', 2),
    };
  }

  String _serverDownloadPath(String directory, String name) {
    if (name != p.basename(name) ||
        name != p.windows.basename(name) ||
        !isAddonJarFileName(name)) {
      throw FormatException('Invalid server JAR filename: $name');
    }
    return p.join(directory, name);
  }

  Future<_ServerDownload> _paperLikeDownload(String type, String mc) async {
    final buildsUrl =
        'https://fill.papermc.io/v3/projects/$type/versions/$mc/builds';
    final buildsRaw = await _httpGetJsonList(buildsUrl);

    // Prefer the highest STABLE build, falling back to the highest build of any
    // channel when a freshly released Minecraft version only has experimental
    // builds. Fill v3 exposes the ready-to-use download URL directly.
    final published = <int>[];
    final stable = <int>[];
    var bestStableBuild = -1;
    String? stableDownloadUrl;
    var bestAnyBuild = -1;
    String? anyDownloadUrl;
    for (final raw in buildsRaw) {
      if (raw is! Map) {
        continue;
      }
      final build = raw['id'];
      final downloads = raw['downloads'];
      if (build is! num || downloads is! Map) {
        continue;
      }
      final primary = downloads['server:default'];
      if (primary is! Map) {
        continue;
      }
      final url = primary['url'];
      if (url is! String || url.trim().isEmpty) {
        continue;
      }
      final buildNumber = build.toInt();
      if (buildNumber > 0) published.add(buildNumber);
      if (buildNumber > bestAnyBuild) {
        bestAnyBuild = buildNumber;
        anyDownloadUrl = url.trim();
      }
      final isStable =
          raw['channel']?.toString().trim().toUpperCase() == 'STABLE';
      if (isStable) stable.add(buildNumber);
      if (isStable && buildNumber > bestStableBuild) {
        bestStableBuild = buildNumber;
        stableDownloadUrl = url.trim();
      }
    }

    final bestBuild = bestStableBuild > 0 ? bestStableBuild : bestAnyBuild;
    final downloadUrl = bestStableBuild > 0
        ? stableDownloadUrl
        : anyDownloadUrl;
    if (bestBuild <= 0 || downloadUrl == null) {
      throw _NoServerBuild('No downloadable $type build found for mc=$mc');
    }

    return _ServerDownload(
      '$type-$mc-$bestBuild.jar',
      downloadUrl,
      '$type build $bestBuild for mc=$mc',
      recent: _recentBuildNumbers(bestStableBuild > 0 ? stable : published),
    );
  }

  Future<_ServerDownload> _purpurDownload(String mc) async {
    final meta = await _httpGetJsonObject(
      'https://api.purpurmc.org/v2/purpur/$mc',
    );
    final builds = meta['builds'];
    int? latestBuild;
    if (builds is Map && builds['latest'] != null) {
      latestBuild = int.tryParse(builds['latest'].toString());
    }
    if (latestBuild == null || latestBuild <= 0) {
      throw _NoServerBuild('Could not resolve latest Purpur build for mc=$mc');
    }

    final all = builds['all'];
    return _ServerDownload(
      'purpur-$mc-$latestBuild.jar',
      'https://api.purpurmc.org/v2/purpur/$mc/$latestBuild/download',
      'purpur build $latestBuild for mc=$mc',
      recent: all is List ? _recentBuildNumbers(all) : const [],
    );
  }

  Future<_ServerDownload> _leafDownload(String mc) async {
    final release = await _httpGetJsonObject(
      '$_leafReleases/tags/ver-${Uri.encodeComponent(mc)}',
    );
    final asset = _leafJar(release, mc);
    if (asset == null) {
      throw _NoServerBuild('No downloadable Leaf jar for mc=$mc');
    }
    return _ServerDownload(
      asset['name'] as String,
      asset['browser_download_url'] as String,
      "${asset['name']} for mc=$mc",
    );
  }

  Future<_ServerDownload> _canvasDownload(String mc) async {
    final payload = await _httpGetJsonObject(
      'https://canvasmc.io/api/v2/builds/all?project=canvas&channel=$mc&experimental=true',
    );
    final builds = payload['builds'];
    if (builds is! List || builds.isEmpty) {
      throw _NoServerBuild('No Canvas builds available for mc=$mc');
    }

    final published = <Object?>[];
    final stable = <Object?>[];
    Map<String, dynamic>? selectedStable;
    Map<String, dynamic>? selectedAny;
    for (final raw in builds) {
      if (raw is! Map) {
        continue;
      }
      final candidate = Map<String, dynamic>.from(raw);
      // Failed Jenkins builds are listed without artifacts, so they have no
      // download URL and must be skipped.
      final candidateUrl = candidate['downloadUrl']?.toString().trim() ?? '';
      if (candidateUrl.isEmpty) {
        continue;
      }
      published.add(candidate['buildNumber']);
      final experimental = candidate['isExperimental'] == true;
      if (!experimental) {
        stable.add(candidate['buildNumber']);
        selectedStable = _newerCanvasBuild(selectedStable, candidate);
      }
      selectedAny = _newerCanvasBuild(selectedAny, candidate);
    }
    final selected = selectedStable ?? selectedAny;
    if (selected == null) {
      throw _NoServerBuild('No downloadable Canvas build found for mc=$mc');
    }

    final downloadUrl = selected['downloadUrl'].toString().trim();
    final buildNumber = selected['buildNumber']?.toString().trim() ?? 'unknown';
    final channel =
        selected['channelVersion']?.toString().trim().isNotEmpty == true
        ? selected['channelVersion'].toString().trim()
        : mc;
    return _ServerDownload(
      'canvas-$channel-$buildNumber.jar',
      downloadUrl,
      'canvas build $buildNumber for mc=$channel',
      recent: _recentBuildNumbers(selectedStable == null ? published : stable),
    );
  }

  Map<String, dynamic> _newerCanvasBuild(
    Map<String, dynamic>? current,
    Map<String, dynamic> candidate,
  ) {
    if (current == null) {
      return candidate;
    }

    final currentNumber = int.tryParse(
      current['buildNumber']?.toString().trim() ?? '',
    );
    final candidateNumber = int.tryParse(
      candidate['buildNumber']?.toString().trim() ?? '',
    );
    if (candidateNumber == null) {
      return current;
    }
    if (currentNumber == null || candidateNumber > currentNumber) {
      return candidate;
    }
    return current;
  }

  Future<_ServerDownload> _fabricDownload(
    String mc,
    String? loaderInput,
    String? installerInput,
  ) async {
    final loaders = loaderInput != null && loaderInput.isNotEmpty
        ? [loaderInput]
        : await _fabricLoaders(mc);
    final loader = loaders.last;
    final installer = installerInput != null && installerInput.isNotEmpty
        ? installerInput
        : await _resolveLatestFabricInstaller();

    final downloadUrl =
        'https://meta.fabricmc.net/v2/versions/loader/$mc/$loader/$installer/server/jar';
    return _ServerDownload(
      'fabric-$mc-loader.$loader-installer.$installer.jar',
      downloadUrl,
      'fabric server launcher for mc=$mc loader=$loader installer=$installer',
      recent: loaders.reversed.take(6).toList(),
    );
  }

  Future<_ServerDownload> _forgeDownload(String mc, String? loaderInput) async {
    final loader = loaderInput != null && loaderInput.isNotEmpty
        ? loaderInput
        : await _resolveLatestForgeLoader(mc);
    final full = '$mc-$loader';
    final downloadUrl =
        'https://maven.minecraftforge.net/net/minecraftforge/forge/$full/forge-$full-installer.jar';
    return _ServerDownload(
      'forge-$full-installer.jar',
      downloadUrl,
      'forge installer for mc=$mc loader=$loader',
    );
  }

  Future<_ServerDownload> _mohistDownload(String mc) async {
    final base = '$_mohistProject/${Uri.encodeComponent(mc)}/builds';
    final latest = await _httpGetJsonObject('$base/latest');
    final latestBuild = latest['id'];
    final expectedSha256 = latest['file_sha256'];
    if (latestBuild is! int ||
        latestBuild <= 0 ||
        expectedSha256 is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(expectedSha256)) {
      throw _NativeCommandException(
        'Invalid Mohist build metadata for mc=$mc',
        1,
      );
    }

    return _ServerDownload(
      'mohist-$mc-$latestBuild.jar',
      '$base/$latestBuild/download',
      'Mohist build $latestBuild for mc=$mc',
      sha256: expectedSha256,
    );
  }

  Future<_ServerDownload> _neoForgeDownload(
    String mc,
    String? loaderInput,
  ) async {
    final loader = loaderInput != null && loaderInput.isNotEmpty
        ? loaderInput
        : await _resolveLatestNeoForgeLoader(mc);
    final downloadUrl =
        'https://maven.neoforged.net/releases/net/neoforged/neoforge/$loader/neoforge-$loader-installer.jar';
    return _ServerDownload(
      'neoforge-$loader-installer.jar',
      downloadUrl,
      'neoforge installer for loader=$loader',
    );
  }

  Future<String> _buildWithBuildTools(
    ConsumerProfile profile,
    String mc,
    _NativeIoBuffer io, {
    bool force = false,
  }) async {
    final buildDir = _buildDir(profile, 'spigot');
    final toolsDir = p.join(buildDir, 'tools');
    Directory(buildDir).createSync(recursive: true);
    Directory(toolsDir).createSync(recursive: true);

    // Spigot has no build API, but the version manifest carries the Jenkins
    // build the refs point at. Naming the jar after it makes "is this the
    // newest Spigot?" answerable without a ten-minute BuildTools compile.
    final spigotBuild = await _resolveSpigotBuildNumber(mc);
    final output = p.join(
      buildDir,
      spigotBuild == null ? 'spigot-$mc.jar' : 'spigot-$mc-$spigotBuild.jar',
    );
    // Only a positively resolved build number proves the cached jar is the
    // current upstream one. If the lookup failed, compile rather than trust an
    // unnumbered jar of unknown age — otherwise a single network hiccup pins
    // spigot to a stale build forever.
    if (!force && spigotBuild != null && File(output).existsSync()) {
      _registerBuiltJar(profile, 'spigot', output);
      io.write(
        '[OK] spigot build $spigotBuild for mc=$mc is already the newest '
        'upstream build; skipping BuildTools',
      );
      io.write('[INFO] Jar: $output');
      return output;
    }

    final String java = await _runtimeJavaPreflight(
      profile,
      null,
      minecraft: mc,
    );
    final buildToolsUrl =
        Platform.environment['SPIGOT_BUILDTOOLS_URL']?.trim().isNotEmpty == true
        ? Platform.environment['SPIGOT_BUILDTOOLS_URL']!.trim()
        : 'https://hub.spigotmc.org/jenkins/job/BuildTools/lastSuccessfulBuild/artifact/target/BuildTools.jar';
    final buildToolsJar = p.join(toolsDir, 'BuildTools.jar');
    final cachedBuildTools = File(buildToolsJar).existsSync();
    try {
      io.write('[INFO] Refreshing BuildTools.jar from upstream');
      await _downloadToFile(buildToolsUrl, buildToolsJar, io: io);
    } on _NativeCommandException catch (e) {
      if (!cachedBuildTools) {
        rethrow;
      }
      io.error('[WARN] ${e.message}');
      io.error('[WARN] Using cached BuildTools.jar: $buildToolsJar');
    }

    final workDir = p.join(
      buildDir,
      'work-$mc-${DateTime.now().millisecondsSinceEpoch}',
    );
    Directory(workDir).createSync(recursive: true);

    io.write(
      '[INFO] Running BuildTools for Spigot mc=$mc (this can take a while)',
    );
    final File log = File(
      p.join(
        _consumerRoot(profile),
        'state',
        'build-logs',
        'spigot-$mc-${DateTime.now().millisecondsSinceEpoch}.log',
      ),
    );
    io.write('[INFO] Build log: ${log.path}');
    final BuildProcessResult result = await runBuildProcess(
      executable: java,
      arguments: <String>[
        '-jar',
        buildToolsJar,
        '--rev',
        mc,
        '--compile',
        'SPIGOT',
      ],
      workingDirectory: workDir,
      logFile: log,
      onLine: io.stream ? (String line) => stdout.writeln('  $line') : null,
    );
    if (result.exitCode != 0) {
      throw _NativeCommandException(
        'BuildTools failed for mc=$mc (exit ${result.exitCode}).\n'
        '${result.outputTail.join('\n')}\nBuild log: ${log.path}',
        1,
      );
    }

    final builtJars =
        Directory(workDir)
            .listSync(recursive: false, followLinks: false)
            .whereType<File>()
            .where(
              (f) => RegExp(r'^spigot-.*\.jar$').hasMatch(p.basename(f.path)),
            )
            .toList(growable: false)
          ..sort(
            (a, b) => a.lastModifiedSync().compareTo(b.lastModifiedSync()),
          );
    if (builtJars.isEmpty) {
      throw _NativeCommandException(
        'BuildTools completed but no spigot-*.jar was produced',
        1,
      );
    }

    final newest = builtJars.last;
    newest.copySync(output);
    _registerBuiltJar(profile, 'spigot', output);
    // A BuildTools work dir is ~700 MB of decompiled sources and git clones.
    // Now that spigot is part of the bulk pull, leaving them behind would grow
    // the cache by that much on every run. Failed compiles keep theirs so the
    // logs stay inspectable.
    _removeBuildToolsWorkDir(buildDir, workDir, io);
    if (!_keepDownloads) {
      _removeBuildTools(profile, io);
    }
    io.write(
      '[OK] Cached spigot${spigotBuild == null ? '' : ' build $spigotBuild'} '
      'for mc=$mc',
    );
    io.write('[INFO] Jar: $output');
    return output;
  }

  /// Deletes one BuildTools work dir, guarding on it being a `work-*` child of
  /// [buildDir] so a bad path can never take the jar cache with it.
  ///
  /// `Directory.deleteSync(recursive: true)` gives up with ENOTEMPTY partway
  /// through a BuildTools tree (Spotlight drops `.DS_Store` files back into
  /// directories while the walk is running), so `rm -rf` finishes the job.
  void _removeBuildToolsWorkDir(
    String buildDir,
    String workDir,
    _NativeIoBuffer io,
  ) {
    final resolved = p.normalize(p.absolute(workDir));
    if (p.dirname(resolved) != p.normalize(p.absolute(buildDir)) ||
        !p.basename(resolved).startsWith('work-')) {
      io.error('[WARN] Refusing to remove unexpected work dir $resolved');
      return;
    }

    try {
      Directory(resolved).deleteSync(recursive: true);
      return;
    } catch (_) {
      // Fall through to rm -rf.
    }

    if (Platform.isWindows) {
      io.error(
        '[WARN] Could not remove BuildTools work dir $resolved; '
        'close processes using it and remove it manually.',
      );
      return;
    }

    try {
      final ProcessResult result = Process.runSync('rm', <String>[
        '-rf',
        resolved,
      ]);
      if (result.exitCode != 0 || Directory(resolved).existsSync()) {
        io.error(
          '[WARN] Could not remove BuildTools work dir $resolved: '
          '${result.stderr.toString().trim()}',
        );
      }
    } on ProcessException catch (error) {
      io.error('[WARN] Could not remove BuildTools work dir $resolved: $error');
    }
  }

  Future<String?> _resolveSpigotBuildNumber(String mc) async {
    try {
      final payload = await _httpGetJsonObject(
        'https://hub.spigotmc.org/versions/$mc.json',
      );
      final name = payload['name']?.toString().trim() ?? '';
      return RegExp(r'^\d+$').hasMatch(name) ? name : null;
    } catch (_) {
      return null;
    }
  }

  Future<List<String>> _fabricLoaders(String mc) async {
    final payload = await _httpGetJsonList(
      'https://meta.fabricmc.net/v2/versions/loader/$mc',
    );
    final versions = <String>[];
    for (final raw in payload) {
      if (raw is! Map) {
        continue;
      }
      final loader = raw['loader'];
      if (loader is! Map || loader['version'] == null) {
        continue;
      }
      final version = loader['version'].toString().trim();
      if (version.isNotEmpty) {
        versions.add(version);
      }
    }
    versions.sort(_compareDottedVersions);
    if (versions.isEmpty) {
      throw _NoServerBuild('Could not resolve Fabric loader for mc=$mc');
    }
    return versions;
  }

  Future<String> _resolveLatestFabricInstaller() async {
    final payload = await _httpGetJsonList(
      'https://meta.fabricmc.net/v2/versions/installer',
    );
    final versions = <String>[];
    for (final raw in payload) {
      if (raw is! Map) {
        continue;
      }
      final version = raw['version']?.toString().trim() ?? '';
      if (version.isNotEmpty) {
        versions.add(version);
      }
    }
    versions.sort(_compareDottedVersions);
    if (versions.isEmpty) {
      throw _NativeCommandException('Could not resolve Fabric installer', 1);
    }
    return versions.last;
  }

  // The promoted download remains authoritative if Maven history is
  // unavailable or a newer loader has yet to be promoted.
  Future<List<String>> _recentForgeLoaders(
    String mc,
    String jar,
    List<String> promoted,
  ) async {
    try {
      final loaders = await _forgeLoaders(
        mc,
      ).timeout(const Duration(seconds: 3));
      final latest = serverBuildLabel('forge', mc, jar);
      final selected = loaders.indexOf(latest ?? '');
      if (selected >= 0) {
        return loaders.sublist(0, selected + 1).reversed.toList();
      }
    } on Exception {
      // Optional build history.
    }
    return promoted;
  }

  List<String> _promotedForgeLoaders(Map promos, String mc) => {
    for (final key in ['$mc-latest', '$mc-recommended'])
      if (promos[key] case final String value when value.trim().isNotEmpty)
        value.trim(),
  }.toList();

  Future<String> _resolveLatestForgeLoader(String mc) async {
    try {
      final promotions = await _httpGetJsonObject(_forgePromotions);
      final promos = promotions['promos'];
      if (promos is Map) {
        final loaders = _promotedForgeLoaders(promos, mc);
        if (loaders.isNotEmpty) return loaders.first;
      }
    } catch (_) {}
    return (await _forgeLoaders(mc)).last;
  }

  Future<List<String>> _forgeLoaders(String mc) async {
    final metadata = await _httpGetText(
      'https://maven.minecraftforge.net/net/minecraftforge/forge/maven-metadata.xml',
    );
    final versions = RegExp(r'<version>([^<]+)</version>')
        .allMatches(metadata)
        .map((m) => m.group(1)!.trim())
        .toList(growable: false);
    final matches = versions
        .where((v) => v.startsWith('$mc-'))
        .toList(growable: false);
    if (matches.isEmpty) {
      throw _NativeCommandException(
        'Could not resolve Forge loader for mc=$mc',
        1,
      );
    }
    final loaders =
        matches.map((full) => full.substring('$mc-'.length)).toList()
          ..sort(_compareDottedVersions);
    return loaders;
  }

  Future<String> _resolveLatestNeoForgeLoader(String mc) async {
    final versions = await _neoForgeReleases();
    final matches = versions
        .where(
          (String version) => minecraftVersionFromNeoForgeLoader(version) == mc,
        )
        .toList(growable: false);
    if (matches.isEmpty) {
      throw _NativeCommandException(
        'Could not resolve NeoForge loader for mc=$mc',
        1,
      );
    }
    matches.sort(_compareDottedVersions);
    return matches.last;
  }

  Future<Map<String, dynamic>> _httpGetJsonObject(String url) async {
    final text = await _httpGetText(url);
    final decoded = jsonDecode(text);
    if (decoded is Map<String, dynamic>) {
      return decoded;
    }
    if (decoded is Map) {
      return Map<String, dynamic>.from(decoded);
    }
    throw _NativeCommandException('Expected JSON object from $url', 1);
  }

  Future<List<dynamic>> _httpGetJsonList(String url) async {
    final text = await _httpGetText(url);
    final decoded = jsonDecode(text);
    if (decoded is List<dynamic>) {
      return decoded;
    }
    if (decoded is List) {
      return List<dynamic>.from(decoded);
    }
    throw _NativeCommandException('Expected JSON list from $url', 1);
  }

  Future<String> _httpErrorText(HttpClientResponse response) async {
    final bytes = <int>[];
    await for (final chunk in response.timeout(const Duration(seconds: 15))) {
      final remaining = 4096 - bytes.length;
      bytes.addAll(chunk.take(remaining));
      if (chunk.length >= remaining) break;
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<String> _httpGetText(String url) async {
    Object? lastError;
    for (var attempt = 1; attempt <= 3; attempt++) {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15);
      try {
        final request = await client.getUrl(Uri.parse(url));
        request.headers.set(
          HttpHeaders.userAgentHeader,
          'multiplexor/$multiplexorVersion',
        );
        final response = await request.close().timeout(
          const Duration(seconds: 30),
        );
        if (response.statusCode < 200 || response.statusCode >= 300) {
          final body = await _httpErrorText(response);
          throw _NativeCommandException(
            'HTTP ${response.statusCode} from $url${body.trim().isEmpty ? '' : ': ${body.trim()}'}',
            1,
          );
        }
        return await response
            .timeout(const Duration(seconds: 30))
            .transform(utf8.decoder)
            .join();
      } on _NativeCommandException {
        rethrow;
      } catch (e) {
        lastError = e;
        if (attempt < 3) {
          await Future<void>.delayed(Duration(milliseconds: 200 * attempt));
          continue;
        }
      } finally {
        client.close(force: true);
      }
    }
    throw _NativeCommandException('Request failed for $url: $lastError', 1);
  }

  Future<void> _downloadToFile(
    String url,
    String outputPath, {
    _NativeIoBuffer? io,
  }) async {
    final out = File(outputPath);
    out.parent.createSync(recursive: true);
    Object? lastError;
    final bool showProgress =
        (io?.stream ?? false) &&
        (io?.inlineProgress ?? false) &&
        stdout.hasTerminal;
    final label = p.basename(outputPath);

    void clearProgressLine() {
      if (showProgress) {
        stdout.write('\r\x1B[2K');
      }
    }

    for (var attempt = 1; attempt <= 3; attempt++) {
      final temporary = out.parent.createTempSync('.download-');
      final tmp = File(p.join(temporary.path, 'artifact'));

      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15);
      try {
        final request = await client.getUrl(Uri.parse(url));
        request.headers.set(
          HttpHeaders.userAgentHeader,
          'multiplexor/$multiplexorVersion',
        );
        final response = await request.close().timeout(
          const Duration(seconds: 30),
        );
        if (response.statusCode < 200 || response.statusCode >= 300) {
          final body = await _httpErrorText(response);
          throw _NativeCommandException(
            'Failed download from $url (HTTP ${response.statusCode})${body.trim().isEmpty ? '' : ': ${body.trim()}'}',
            1,
          );
        }

        final total = response.contentLength;
        var received = 0;
        var lastDraw = DateTime.fromMillisecondsSinceEpoch(0);
        final sink = await tmp.open(mode: FileMode.writeOnly);
        try {
          await for (final List<int> chunk in response.timeout(
            const Duration(seconds: 45),
          )) {
            await sink.writeFrom(chunk);
            received += chunk.length;
            if (showProgress) {
              final now = DateTime.now();
              if (now.difference(lastDraw).inMilliseconds >= 100) {
                lastDraw = now;
                final progress = total > 0
                    ? '${_formatBytes(received)} / ${_formatBytes(total)} '
                          '(${(received * 100 ~/ total)}%)'
                    : _formatBytes(received);
                stdout.write('\r\x1B[2K  downloading $label  $progress');
              }
            }
          }
          await sink.flush();
        } finally {
          await sink.close();
        }
        clearProgressLine();
        tmp.renameSync(out.path);
        return;
      } on _NativeCommandException {
        clearProgressLine();
        rethrow;
      } catch (e) {
        clearProgressLine();
        lastError = e;
        if (attempt < 3) {
          await Future<void>.delayed(Duration(milliseconds: 200 * attempt));
          continue;
        }
      } finally {
        client.close(force: true);
        temporary.deleteSync(recursive: true);
      }
    }
    throw _NativeCommandException('Download failed for $url: $lastError', 1);
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) {
      return '$bytes B';
    }
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  void _registerBuiltJar(ConsumerProfile profile, String type, String jarPath) {
    final absolute = File(jarPath).absolute.path;
    final latest = p.join(_buildDir(profile, type), 'latest.jar');
    try {
      _replaceWithSymlink(latest, absolute);
    } catch (_) {
      File(latest).deleteSyncSafe();
      File(absolute).copySync(latest);
    }
  }

  /// Absolute paths of every jar an instance still launches from, across all
  /// consumers, so pruning can never delete a server out from under itself.
  ///
  /// An instance is routinely pinned to an older build than the newest one
  /// cached — it keeps running whatever it was created with until the user
  /// updates it.
  Set<String> _jarsInUse() {
    final inUse = <String>{};
    for (final profile in ConsumerProfile.values) {
      for (final instance in _instanceNames(profile)) {
        final source = _serverSource(profile, instance);
        for (final key in const <String>['jar', 'installer']) {
          final value = source[key]?.trim() ?? '';
          if (value.isNotEmpty) {
            inUse.add(_canonicalBuildPath(value));
          }
        }
      }
    }
    return inUse;
  }

  /// Deletes jars a newer build has superseded from one platform's cache,
  /// returning how many went away.
  ///
  /// Runs after every successful build. Failures only warn: a build that
  /// produced a good jar must not be reported as failed just because cleanup
  /// could not remove an old one.
  int _pruneBuildCache(
    ConsumerProfile profile,
    String type,
    _NativeIoBuffer io, {
    bool qualifyConsumer = false,
  }) {
    final label = qualifyConsumer ? '${profile.shortName}/$type' : type;
    final dir = Directory(_buildDir(profile, type));
    if (!dir.existsSync()) {
      return 0;
    }

    final jars = <CachedBuildJar>[];
    try {
      // followLinks: false keeps the latest.jar symlink out of the listing;
      // when it is a copied file instead, the version parser skips it anyway.
      for (final entity in dir.listSync(followLinks: false)) {
        if (entity is! File || !entity.path.endsWith('.jar')) {
          continue;
        }
        jars.add(
          CachedBuildJar(
            path: _canonicalBuildPath(entity.path),
            name: p.basename(entity.path),
            modified: entity.lastModifiedSync(),
          ),
        );
      }
    } catch (e) {
      io.error('[WARN] Could not read the $label build cache to prune it: $e');
      return 0;
    }

    final bool keep = _keepDownloads;
    final stale = keep
        ? planBuildPrune(jars: jars, keepPaths: _jarsInUse())
        : planUnusedBuildPrune(
            jars: jars,
            keepPaths: <String>{..._jarsInUse(), ?_latestBuildTarget(dir.path)},
          );
    var removed = 0;
    var freed = 0;
    for (final jar in stale) {
      try {
        final file = File(jar.path);
        final size = file.lengthSync();
        file.deleteSync();
        removed++;
        freed += size;
      } catch (e) {
        io.error('[WARN] Could not remove build ${jar.name}: $e');
      }
    }

    if (removed > 0) {
      io.write(
        '[OK] Pruned $removed ${keep ? 'superseded' : 'unused'} $label build(s), '
        'freeing ${_formatBytes(freed)}',
      );
    }
    return removed;
  }

  bool get _keepDownloads => StorageSettings(context.metadataDir).keepDownloads;

  /// Prunes [type]'s cache after a build, or every cache when [type] is null.
  /// With downloads not kept, all of [profile]'s caches are pruned, since a
  /// build or update can leave any of them unused.
  void _pruneBuilds(
    ConsumerProfile profile,
    String? type,
    _NativeIoBuffer io, {
    bool qualifyConsumer = false,
  }) {
    if (_keepDownloads) {
      for (final String cached
          in type == null ? _allBuildTypes : <String>[type]) {
        _pruneBuildCache(profile, cached, io, qualifyConsumer: qualifyConsumer);
      }
      return;
    }
    for (final String cached in <String>[
      ..._allBuildTypes,
      'custom',
      'velocity',
    ]) {
      _pruneBuildCache(profile, cached, io, qualifyConsumer: qualifyConsumer);
    }
    _removeBuildTools(profile, io);
  }

  String? _latestBuildTarget(String buildDir) {
    final String latest = p.join(buildDir, 'latest.jar');
    return Link(latest).existsSync() ? _canonicalBuildPath(latest) : null;
  }

  String _canonicalBuildPath(String path) {
    try {
      return File(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      return p.normalize(p.absolute(path));
    }
  }

  void _removeBuildTools(ConsumerProfile profile, _NativeIoBuffer io) {
    final Directory tools = Directory(
      p.join(_buildDir(profile, 'spigot'), 'tools'),
    );
    if (!tools.existsSync()) {
      return;
    }
    try {
      tools.deleteSync(recursive: true);
    } on FileSystemException catch (e) {
      io.error('[WARN] Could not remove BuildTools: $e');
    }
  }

  /// Removes BuildTools work directories sitting in [type]'s build dir.
  ///
  /// Each holds roughly 700 MB of decompiled sources that BuildTools only
  /// needs while it runs, and an interrupted compile leaves one behind for
  /// good.
  int _pruneBuildToolsWorkDirs(
    ConsumerProfile profile,
    String type,
    _NativeIoBuffer io, {
    bool qualifyConsumer = false,
  }) {
    final label = qualifyConsumer ? '${profile.shortName}/$type' : type;
    final buildDir = _buildDir(profile, type);
    final dir = Directory(buildDir);
    if (!dir.existsSync()) {
      return 0;
    }

    var removed = 0;
    for (final entity in dir.listSync(followLinks: false)) {
      if (entity is! Directory ||
          !p.basename(entity.path).startsWith('work-')) {
        continue;
      }
      _removeBuildToolsWorkDir(buildDir, entity.path, io);
      if (!entity.existsSync()) {
        removed++;
      }
    }

    if (removed > 0) {
      io.write(
        '[OK] Removed $removed leftover BuildTools work dir(s) from $label',
      );
    }
    return removed;
  }

  /// One-shot cleanup of build caches: superseded jars plus any BuildTools
  /// work directory an interrupted spigot compile left behind.
  ///
  /// Unlike the automatic prune that follows a build, this sweeps every
  /// consumer. Cleanup is a housekeeping command, and making the user cycle
  /// the active consumer four times to reclaim their disk would be silly.
  Future<void> _buildPrune(String target, _NativeIoBuffer io) async {
    final normalized = target.toLowerCase();
    if (normalized != 'all' && !_allBuildTypes.contains(normalized)) {
      throw _NativeCommandException(
        'Usage: build prune [all|${_allBuildTypes.join('|')}]',
        2,
      );
    }

    final bool keep = _keepDownloads;
    final types = normalized == 'all'
        ? <String>[
            ..._allBuildTypes,
            if (!keep) ...<String>['custom', 'velocity'],
          ]
        : <String>[normalized];
    var removed = 0;
    for (final consumer in ConsumerProfile.values) {
      if (!keep && normalized == 'all') {
        _removeBuildTools(consumer, io);
      }
      for (final type in types) {
        removed += _pruneBuildCache(consumer, type, io, qualifyConsumer: true);
        removed += _pruneBuildToolsWorkDirs(
          consumer,
          type,
          io,
          qualifyConsumer: true,
        );
      }
    }
    if (removed == 0) {
      io.write('[OK] Build caches are already clean');
    }
  }

  Future<void> _buildListAll(
    ConsumerProfile profile,
    String target,
    _NativeIoBuffer io,
  ) async {
    if (target == 'all') {
      for (var i = 0; i < _allBuildTypes.length; i++) {
        await _buildListAll(profile, _allBuildTypes[i], io);
        if (i != _allBuildTypes.length - 1) {
          io.write('');
        }
      }
      return;
    }

    if (!_allBuildTypes.contains(target)) {
      throw _NativeCommandException(
        'Usage: build list-all [paper|purpur|spigot|folia|canvas|leaf|forge|mohist|fabric|neoforge]',
        2,
      );
    }

    io.write('$target builds:');
    final dir = Directory(_buildDir(profile, target));
    if (!dir.existsSync()) {
      io.write('  (none)');
      return;
    }

    final List<String> jars = <String>[
      for (final File jar in _jarsIn(dir)) jar.path,
    ]..sort();

    if (jars.isEmpty) {
      io.write('  (none)');
      return;
    }

    for (final jar in jars.reversed) {
      io.write('  $jar');
    }
  }

  Future<void> _buildVersions(
    ConsumerProfile profile,
    String target,
    _NativeIoBuffer io,
  ) async {
    if (target == 'all') {
      final List<String> groups = await boundedMap<String, String>(
        _allBuildTypes,
        (String type) async {
          final _NativeIoBuffer captured = _NativeIoBuffer(stream: false);
          await _buildVersions(profile, type, captured);
          return captured.result(0).stdout;
        },
      );
      for (final String group in groups) {
        for (final String line in group.trimRight().split('\n')) {
          io.write(line);
        }
        io.write('');
      }
      return;
    }

    if (!_allBuildTypes.contains(target)) {
      throw _NativeCommandException(
        'Usage: build versions [paper|purpur|spigot|folia|canvas|leaf|forge|mohist|fabric|neoforge]',
        2,
      );
    }

    io.write('$target supported Minecraft versions:');
    final versions = await _buildSupportedVersions(target);
    if (versions.isEmpty) {
      io.write('  (none: upstream metadata unavailable)');
      return;
    }
    for (final version in versions) {
      io.write('  - $version');
    }
  }

  /// Machine-readable jar-cache report: one `<type>\t<jarBasename>\t<ageSeconds>`
  /// line per cached jar, newest first. Feeds the wizard's automatic
  /// refresh decisions and its "builds updated Xh ago" status footer.
  void _buildCacheInfo(
    ConsumerProfile profile,
    String target,
    String? mcFilter,
    _NativeIoBuffer io,
  ) {
    if (target != 'all' && !_allBuildTypes.contains(target)) {
      throw _NativeCommandException(
        'Usage: build cache-info [all|paper|purpur|spigot|folia|canvas|leaf|forge|mohist|fabric|neoforge] [--mc <version>]',
        2,
      );
    }
    final types = target == 'all' ? _allBuildTypes : <String>[target];
    for (final type in types) {
      for (final item in _cachedServerBuilds(profile, type)) {
        if (mcFilter == null ||
            mcFilter.isEmpty ||
            item.matchesVersion(mcFilter)) {
          io.write('$type\t${item.jarName}\t${item.age.inSeconds}');
        }
      }
    }
  }

  List<BuildCacheEntry> _cachedServerBuilds(
    ConsumerProfile profile,
    String type,
  ) {
    // A read-only check must not initialize a consumer's directories.
    final dir = Directory(
      p.join(consumerService.rootFor(profile), 'builds', type),
    );
    if (!dir.existsSync()) return const [];
    final now = DateTime.now();
    return [
      for (final File file in _jarsIn(dir))
        if (p.basename(file.path) != 'latest.jar')
          BuildCacheEntry(
            type: type,
            jarName: p.basename(file.path),
            age: Duration(
              microseconds: max(
                0,
                now.difference(file.lastModifiedSync()).inMicroseconds,
              ),
            ),
          ),
    ]..sort((a, b) => a.age.compareTo(b.age));
  }

  Future<String> _resolveLatestMcVersion(String type) async {
    final normalized = type.toLowerCase();

    final upstream = await _resolveLatestSupportedMcVersion(normalized);
    if (upstream != null && upstream.isNotEmpty) {
      return upstream;
    }

    if (upstreamRepositoryTypes.contains(normalized)) {
      final stable = await _repoLatestStableVersion(normalized);
      if (stable != null && stable.isNotEmpty) {
        return stable;
      }
    }

    final latestRelease = await _latestMinecraftRelease();
    if (latestRelease.isNotEmpty) {
      return latestRelease;
    }

    throw _NativeCommandException(
      'Could not resolve latest Minecraft version for $type',
      2,
    );
  }

  Future<List<String>> _buildSupportedVersions(String type) async {
    try {
      final upstream = await _resolveSupportedMcVersions(type);
      if (upstream.isNotEmpty) {
        return upstream;
      }
    } catch (_) {}

    if (upstreamRepositoryTypes.contains(type)) {
      return _repoStableVersions(type);
    }

    return const <String>[];
  }

  Future<List<String>> _resolveSupportedMcVersions(
    String type, {
    Map<String, List<String>>? history,
  }) {
    switch (type) {
      case 'paper':
      case 'folia':
        return _resolvePaperLikeMcVersions(type);
      case 'purpur':
        return _resolvePurpurMcVersions();
      case 'leaf':
        return _resolveLeafMcVersions();
      case 'canvas':
        return _resolveCanvasMcVersions();
      case 'fabric':
        return _resolveFabricMcVersions();
      case 'forge':
        return _resolveForgeMcVersions(history: history);
      case 'mohist':
        return _resolveMohistMcVersions(history: history);
      case 'neoforge':
        return _resolveNeoForgeMcVersions(history: history);
      case 'spigot':
        return _resolveSpigotMcVersions();
      default:
        return Future<List<String>>.value(const <String>[]);
    }
  }

  Future<String> _latestMinecraftRelease() async {
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse(
          'https://piston-meta.mojang.com/mc/game/version_manifest_v2.json',
        ),
      );
      final response = await request.close();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return '';
      }
      final payload = await response.transform(utf8.decoder).join();
      final decoded = jsonDecode(payload);
      if (decoded is! Map<String, dynamic>) {
        return '';
      }
      final latest = decoded['latest'];
      if (latest is! Map<String, dynamic>) {
        return '';
      }
      final release = latest['release'];
      if (release is String && release.trim().isNotEmpty) {
        return release.trim();
      }
      return '';
    } catch (_) {
      return '';
    } finally {
      client.close(force: true);
    }
  }

  Future<String?> _resolveLatestSupportedMcVersion(String type) async {
    try {
      switch (type) {
        case 'paper':
        case 'folia':
          return await _resolveLatestPaperLikeMcVersion(type);
        case 'purpur':
          return await _resolveLatestPurpurMcVersion();
        case 'leaf':
          return await _resolveLatestLeafMcVersion();
        case 'canvas':
          return await _resolveLatestCanvasMcVersion();
        case 'fabric':
          return await _resolveLatestFabricMcVersion();
        case 'forge':
          return await _resolveLatestForgeMcVersion();
        case 'mohist':
          return await _resolveLatestMohistMcVersion();
        case 'neoforge':
          return await _resolveLatestNeoForgeMcVersion();
        case 'spigot':
          return await _resolveLatestSpigotMcVersion();
      }
    } catch (_) {}

    return null;
  }

  Future<String?> _resolveLatestPaperLikeMcVersion(String type) async {
    final versions = await _resolvePaperLikeMcVersions(type);
    return versions.isEmpty ? null : versions.last;
  }

  Future<String?> _resolveLatestPurpurMcVersion() async {
    final versions = await _resolvePurpurMcVersions();
    return versions.isEmpty ? null : versions.last;
  }

  Future<String?> _resolveLatestCanvasMcVersion() async {
    final versions = await _resolveCanvasMcVersions();
    return versions.isEmpty ? null : versions.last;
  }

  Future<List<String>> _resolvePaperLikeMcVersions(String type) async {
    final payload = await _httpGetJsonObject(
      'https://fill.papermc.io/v3/projects/$type',
    );
    final versionsRaw = payload['versions'];
    if (versionsRaw is! Map) {
      return const <String>[];
    }
    // Fill v3 groups patch releases under their major.minor key, e.g.
    // {"26.1": ["26.1.2", "26.1.1"], "1.21": ["1.21.11", ...]}.
    final flattened = <String>[];
    for (final group in versionsRaw.values) {
      if (group is List) {
        flattened.addAll(group.map((value) => value?.toString() ?? ''));
      }
    }
    return _stableSortedMcVersions(flattened);
  }

  Future<List<String>> _resolvePurpurMcVersions() async {
    final payload = await _httpGetJsonObject(
      'https://api.purpurmc.org/v2/purpur',
    );
    final versionsRaw = payload['versions'];
    if (versionsRaw is! List) {
      return const <String>[];
    }
    return _stableSortedMcVersions(versionsRaw);
  }

  static const _leafReleases =
      'https://api.github.com/repos/Winds-Studio/Leaf/releases';

  Map? _leafJar(Map release, String mc) {
    if (!_isStableMcVersion(mc) ||
        release['tag_name'] != 'ver-$mc' ||
        release['draft'] == true ||
        release['assets'] is! List) {
      return null;
    }
    final jar = RegExp(
      '^leaf-${RegExp.escape(mc)}(?:-[0-9]+|-mojmap)?\\.jar\$',
    );
    return (release['assets'] as List)
        .whereType<Map>()
        .where(
          (asset) =>
              asset['name'] is String &&
              jar.hasMatch(asset['name'] as String) &&
              asset['browser_download_url'] is String,
        )
        .firstOrNull;
  }

  Future<List<String>> _resolveLeafMcVersions() async {
    final versions = <String>[];
    for (var page = 1; ; page++) {
      final releases = await _httpGetJsonList(
        '$_leafReleases?per_page=100&page=$page',
      );
      for (final release in releases.whereType<Map>()) {
        final tag = release['tag_name'];
        if (tag is! String || !tag.startsWith('ver-')) continue;
        final mc = tag.substring(4);
        if (_leafJar(release, mc) != null) versions.add(mc);
      }
      if (releases.length < 100) break;
    }
    return _stableSortedMcVersions(versions);
  }

  Future<String?> _resolveLatestLeafMcVersion() async {
    final versions = await _resolveLeafMcVersions();
    return versions.isEmpty ? null : versions.last;
  }

  Future<List<String>> _resolveCanvasMcVersions() async {
    final payload = await _httpGetJsonObject(
      'https://canvasmc.io/api/v2/builds/all?project=canvas&experimental=true',
    );
    final buildsRaw = payload['builds'];
    if (buildsRaw is! List) {
      return const <String>[];
    }

    final versions = <String>{};
    for (final raw in buildsRaw) {
      if (raw is! Map) {
        continue;
      }
      final candidate = raw['channelVersion']?.toString().trim() ?? '';
      if (_isStableMcVersion(candidate)) {
        versions.add(candidate);
      }
    }
    return _stableSortedMcVersions(versions);
  }

  Future<String?> _resolveLatestFabricMcVersion() async {
    final latestRelease = await _latestMinecraftRelease();
    if (latestRelease.isNotEmpty &&
        await _fabricSupportsMcVersion(latestRelease)) {
      return latestRelease;
    }

    final payload = await _httpGetJsonList(
      'https://meta.fabricmc.net/v2/versions/game',
    );
    final versions = <String>{};
    for (final raw in payload) {
      if (raw is! Map) {
        continue;
      }
      if (raw['stable'] != true) {
        continue;
      }
      final version = raw['version']?.toString().trim() ?? '';
      if (_isStableMcVersion(version)) {
        versions.add(version);
      }
    }

    final ordered = versions.toList(growable: false)..sort(_compareVersions);
    for (final version in ordered.reversed) {
      if (await _fabricSupportsMcVersion(version)) {
        return version;
      }
    }
    return null;
  }

  Future<List<String>> _resolveFabricMcVersions() async {
    final payload = await _httpGetJsonList(
      'https://meta.fabricmc.net/v2/versions/game',
    );
    final versions = <String>{};
    for (final raw in payload) {
      if (raw is! Map) {
        continue;
      }
      if (raw['stable'] != true) {
        continue;
      }
      final version = raw['version']?.toString().trim() ?? '';
      if (_isStableMcVersion(version)) {
        versions.add(version);
      }
    }
    return _stableSortedMcVersions(versions);
  }

  Future<String?> _resolveLatestForgeMcVersion() async {
    final versions = await _resolveForgeMcVersions();
    return versions.isEmpty ? null : versions.last;
  }

  static const _forgePromotions =
      'https://files.minecraftforge.net/net/minecraftforge/forge/promotions_slim.json';

  Future<List<String>> _resolveForgeMcVersions({
    Map<String, List<String>>? history,
  }) async {
    final payload = await _httpGetJsonObject(_forgePromotions);
    final promosRaw = payload['promos'];
    if (promosRaw is! Map) {
      return const <String>[];
    }

    final versions = <String>{};
    for (final entry in promosRaw.entries) {
      final key = entry.key.toString().trim();
      if (!key.endsWith('-latest') && !key.endsWith('-recommended')) {
        continue;
      }
      final version = key.split('-').first.trim();
      if (_isStableMcVersion(version)) {
        versions.add(version);
      }
    }
    if (history != null) {
      for (final mc in versions) {
        history[mc] = _promotedForgeLoaders(promosRaw, mc);
      }
    }
    return _stableSortedMcVersions(versions);
  }

  Future<String?> _resolveLatestMohistMcVersion() async {
    final List<String> versions = await _resolveMohistMcVersions();
    return versions.isEmpty ? null : versions.last;
  }

  static const _mohistProject = 'https://api.mohistmc.com/project/mohist';

  Future<List<String>> _resolveMohistMcVersions({
    Map<String, List<String>>? history,
  }) async {
    final advertised = await _httpGetJsonList('$_mohistProject/versions');
    final downloadable = <String>[];
    for (final version in _stableSortedMcVersions(
      advertised.whereType<Map>().map((entry) => entry['name']),
    )) {
      try {
        final builds = await _httpGetJsonList(
          '$_mohistProject/$version/builds',
        );
        if (builds.whereType<Map>().any((build) => build['id'] is int)) {
          downloadable.add(version);
          history?[version] = _recentBuildNumbers(
            builds.whereType<Map>().map((build) => build['id']),
          );
        }
      } on _NativeCommandException {
        continue;
      }
    }
    return downloadable;
  }

  Future<String?> _resolveLatestNeoForgeMcVersion() async {
    final versions = await _resolveNeoForgeMcVersions();
    return versions.isEmpty ? null : versions.last;
  }

  Future<Iterable<String>> _neoForgeReleases() async {
    final metadata = await _httpGetText(
      'https://maven.neoforged.net/releases/net/neoforged/neoforge/maven-metadata.xml',
    );
    return RegExp(
      r'<version>([^<]+)</version>',
    ).allMatches(metadata).map((m) => m.group(1)!.trim());
  }

  Future<List<String>> _resolveNeoForgeMcVersions({
    Map<String, List<String>>? history,
  }) async {
    final versions = <String>{};
    for (final id in await _neoForgeReleases()) {
      final mc = minecraftVersionFromNeoForgeLoader(id);
      if (mc == null) continue;
      versions.add(mc);
      if (history != null) (history[mc] ??= []).add(id);
    }
    if (history != null && versions.isNotEmpty) {
      for (final loaders in history.values) {
        loaders.sort((a, b) => _compareDottedVersions(b, a));
      }
    }
    return _stableSortedMcVersions(versions);
  }

  Future<String?> _resolveLatestSpigotMcVersion() async {
    final versions = await _resolveSpigotMcVersions();
    return versions.isEmpty ? null : versions.last;
  }

  Future<List<String>> _resolveSpigotMcVersions() async {
    final html = await _httpGetText('https://hub.spigotmc.org/versions/');
    final versions = RegExp(r'href="(\d+\.\d+(?:\.\d+)?)\.json"')
        .allMatches(html)
        .map((m) => m.group(1)?.trim() ?? '')
        .where(_isStableMcVersion)
        .toSet();
    return _stableSortedMcVersions(versions);
  }

  Future<bool> _fabricSupportsMcVersion(String mc) async {
    try {
      final payload = await _httpGetJsonList(
        'https://meta.fabricmc.net/v2/versions/loader/$mc',
      );
      return payload.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  List<String> _stableSortedMcVersions(Iterable<dynamic> values) {
    return values
        .map((value) => value?.toString().trim() ?? '')
        .where(_isStableMcVersion)
        .toSet()
        .toList(growable: false)
      ..sort(_compareVersions);
  }

  bool _isStableMcVersion(String value) {
    return RegExp(r'^\d+\.\d+(\.\d+)?$').hasMatch(value.trim());
  }

  Future<List<String>> _repoStableVersions(String type) async {
    final ProcessResult result = await _runProcess('git', <String>[
      'ls-remote',
      '--refs',
      upstreamRepositoryUrl(type),
      'refs/heads/ver/*',
    ]);
    return result.exitCode == 0
        ? upstreamReleaseVersions(result.stdout.toString())
        : const <String>[];
  }

  Future<String?> _repoLatestStableVersion(String type) async {
    final versions = await _repoStableVersions(type);
    if (versions.isEmpty) {
      return null;
    }
    return versions.last;
  }

  int _compareVersions(String a, String b) {
    final av = _Version.parse(a);
    final bv = _Version.parse(b);
    return av.compareTo(bv);
  }

  int _compareDottedVersions(String a, String b) {
    final av = _versionNumberParts(a);
    final bv = _versionNumberParts(b);
    final length = av.length > bv.length ? av.length : bv.length;
    for (var i = 0; i < length; i++) {
      final left = i < av.length ? av[i] : 0;
      final right = i < bv.length ? bv[i] : 0;
      if (left != right) {
        return left.compareTo(right);
      }
    }
    return a.compareTo(b);
  }

  List<int> _versionNumberParts(String value) {
    return RegExp(r'\d+')
        .allMatches(value)
        .map((match) => int.parse(match.group(0)!))
        .toList(growable: false);
  }

  Map<String, String> _parseOptions(List<String> args) {
    final options = <String, String>{};

    for (var i = 0; i < args.length; i++) {
      final arg = args[i];

      if (!arg.startsWith('--')) {
        throw _NativeCommandException('Unknown argument: $arg', 2);
      }

      final key = arg.substring(2);
      if (key == 'auto-build' || key == 'isolated' || key == 'force') {
        options[key] = 'true';
        continue;
      }

      if (i + 1 >= args.length) {
        throw _NativeCommandException('Missing value for --$key', 2);
      }

      final value = args[i + 1].trim();
      options[key] = value;
      i++;
    }

    return options;
  }

  _ServerCreateArguments _parseServerCreateArguments(List<String> args) {
    final List<String> optionArgs = <String>[];
    final List<String> artifacts = <String>[];
    final Set<String> dropinFlags = <String>{};
    for (int index = 0; index < args.length; index++) {
      if (args[index] == '--mod-dropins' || args[index] == '--plugin-dropins') {
        dropinFlags.add(args[index].substring(2));
        continue;
      }
      if (args[index] != '--artifact') {
        optionArgs.add(args[index]);
        continue;
      }
      if (index + 1 >= args.length) {
        throw _NativeCommandException('Missing value for --artifact', 2);
      }
      artifacts.add(args[++index]);
    }
    final Map<String, String> options = _parseOptions(optionArgs);
    for (final String flag in dropinFlags) {
      options[flag] = 'true';
    }
    return _ServerCreateArguments(
      options: options,
      artifacts: List<String>.unmodifiable(artifacts),
    );
  }

  List<File> _resolveSelectedDropinArtifacts(
    ConsumerProfile profile,
    List<String> names,
  ) {
    final String source = _dropinsSource(
      profile,
      mods: !_isPluginConsumer(profile),
    );
    final List<File> files = <File>[];
    final Set<String> seen = <String>{};
    for (final String rawName in names) {
      final String name = rawName.trim();
      if (name.isEmpty ||
          p.basename(name) != name ||
          p.windows.basename(name) != name ||
          !name.toLowerCase().endsWith('.jar')) {
        throw _NativeCommandException(
          'Invalid drop-in artifact name: $rawName',
          2,
        );
      }
      if (!seen.add(name)) {
        continue;
      }
      final File file = File(p.join(source, name));
      if (FileSystemEntity.typeSync(file.path, followLinks: true) !=
          FileSystemEntityType.file) {
        throw _NativeCommandException(
          'Drop-in artifact not found: $name ($source)',
          2,
        );
      }
      files.add(file);
    }
    return List<File>.unmodifiable(files);
  }

  void _copySelectedDropinArtifacts(
    ConsumerProfile profile,
    String instance,
    List<File> artifacts,
    _NativeIoBuffer io,
  ) {
    _ensureGameInstance(profile, instance, 'copy Bukkit or mod drop-ins to');
    if (artifacts.isEmpty) {
      return;
    }
    final String target = p.join(
      _instanceDir(profile, instance),
      _isPluginConsumer(profile) ? 'plugins' : 'mods',
    );
    Directory(target).createSync(recursive: true);
    for (final File artifact in artifacts) {
      artifact.copySync(p.join(target, p.basename(artifact.path)));
    }
    io.write(
      '[OK] Copied ${artifacts.length} selected drop-in artifact(s) -> $instance',
    );
    io.write(
      '[INFO] Local artifacts: ${artifacts.map((File file) => p.basename(file.path)).join(', ')}',
    );
  }

  Set<String> _resolveMohistDropinSourcesForCreate({
    required String type,
    required bool isolated,
    required Map<String, String> options,
  }) {
    final bool requestedMods = options['mod-dropins'] == 'true';
    final bool requestedPlugins = options['plugin-dropins'] == 'true';
    final bool hasExplicitSources = requestedMods || requestedPlugins;
    if (type != 'mohist') {
      if (hasExplicitSources) {
        throw _NativeCommandException(
          '--mod-dropins and --plugin-dropins are only valid for Mohist servers',
          2,
        );
      }
      return const <String>{};
    }
    if (isolated && hasExplicitSources) {
      throw _NativeCommandException(
        '--isolated cannot be combined with Mohist drop-in subscriptions',
        2,
      );
    }
    if (isolated) {
      return const <String>{};
    }
    if (!hasExplicitSources) {
      return const <String>{'mods', 'plugins'};
    }
    return <String>{if (requestedMods) 'mods', if (requestedPlugins) 'plugins'};
  }

  void _configureMohistDropins(
    ConsumerProfile profile,
    String instance, {
    required String type,
    required Set<String> sources,
    required _NativeIoBuffer io,
  }) {
    if (type != 'mohist') {
      return;
    }
    final String instanceDir = _instanceDir(profile, instance);
    Directory(p.join(instanceDir, 'mods')).createSync(recursive: true);
    Directory(p.join(instanceDir, 'plugins')).createSync(recursive: true);

    final Map<String, String> metadata = Map<String, String>.from(
      _serverSource(profile, instance),
    );
    final List<String> orderedSources = <String>[
      if (sources.contains('mods')) 'mods',
      if (sources.contains('plugins')) 'plugins',
    ];
    metadata['dropin_sources'] = orderedSources.join(',');
    _writeServerSource(instanceDir, fields: metadata);
    if (orderedSources.isEmpty) {
      io.write('[INFO] Mohist drop-in tracking disabled for $instance');
      return;
    }

    final _DropinSyncReport report = _syncSubscribedDropinsInstance(
      profile,
      instance,
      clean: false,
      strict: false,
      preserveLocalChanges: false,
    );
    io.write(
      '[OK] Mohist tracking ${orderedSources.join(' + ')} drop-ins for $instance',
    );
    if (report.copiedJars.isNotEmpty) {
      io.write('[SYNC] Initial import: ${report.copiedJars.join(', ')}');
    }
    for (final String failure in report.failedJars) {
      io.error('[WARN] Initial Mohist drop-in import failed: $failure');
    }
  }

  Map<String, String> _serverCreateBuildOptions(
    Map<String, String> options,
    String mc,
  ) {
    final buildOptions = <String, String>{'mc': mc};
    for (final key in const <String>['loader', 'installer']) {
      final value = options[key]?.trim();
      if (value != null && value.isNotEmpty) {
        buildOptions[key] = value;
      }
    }
    return buildOptions;
  }

  _RuntimeTargetArgs _parseRuntimeTargetArgs(
    List<String> args, {
    required bool allowNoConsole,
  }) {
    String? instance;
    var noConsole = false;

    for (var i = 0; i < args.length; i++) {
      final arg = args[i].trim();
      if (arg.isEmpty) {
        continue;
      }

      if (arg == '--no-console') {
        if (!allowNoConsole) {
          throw _NativeCommandException('Unknown runtime arg: $arg', 2);
        }
        noConsole = true;
        continue;
      }

      if (arg == '--instance') {
        if (i + 1 >= args.length) {
          throw _NativeCommandException('Missing value for --instance', 2);
        }
        final value = args[i + 1].trim();
        if (value.isEmpty) {
          throw _NativeCommandException('Missing value for --instance', 2);
        }
        instance = value;
        i++;
        continue;
      }

      if (arg.startsWith('--instance=')) {
        final value = arg.substring('--instance='.length).trim();
        if (value.isEmpty) {
          throw _NativeCommandException('Missing value for --instance', 2);
        }
        instance = value;
        continue;
      }

      if (arg.startsWith('--')) {
        throw _NativeCommandException('Unknown runtime arg: $arg', 2);
      }

      if (instance != null) {
        throw _NativeCommandException('Unknown runtime arg: $arg', 2);
      }
      instance = arg;
    }

    return _RuntimeTargetArgs(instance: instance, noConsole: noConsole);
  }

  Future<void> _serverCreateFromJar(
    ConsumerProfile profile,
    String name, {
    required String type,
    required String jarPath,
    String? minecraft,
    bool importJar = false,
    bool isolated = false,
    int? port,
    String? creationToken,
    bool retainCreationOwner = false,
    _NativeIoBuffer? io,
  }) async {
    if (name.trim().isEmpty) {
      throw _NativeCommandException('Server name required', 2);
    }

    final jarFile = File(jarPath);
    if (!jarFile.existsSync()) {
      throw _NativeCommandException('Jar not found: $jarPath', 2);
    }
    var resolvedJarPath = jarFile.absolute.path;
    try {
      resolvedJarPath = jarFile.resolveSymbolicLinksSync();
    } catch (_) {}
    final bool sourceLooksLikeInstaller = _looksLikeInstallerJar(
      resolvedJarPath,
    );
    final String? resolvedMinecraft = inferServerMinecraftVersion(
      serverType: type,
      minecraft: minecraft,
      jarPaths: <String>[resolvedJarPath],
    );
    if (importJar) {
      resolvedJarPath = await _importManagedLaunchJar(profile, resolvedJarPath);
    }

    final normalizedType = type.toLowerCase().trim();
    _instanceCreateBlank(
      profile,
      name,
      isolated: isolated,
      proxy: normalizedType == 'velocity',
      creationToken: creationToken,
      retainCreationOwner:
          retainCreationOwner ||
          normalizedType == 'velocity' && creationToken != null,
      io: io,
    );
    if (port != null) _instanceSetServerPort(profile, name, port);
    final installerBased =
        (normalizedType == 'forge' || normalizedType == 'neoforge') &&
        (sourceLooksLikeInstaller || _looksLikeInstallerJar(resolvedJarPath));
    if (installerBased) {
      await _serverCreateFromInstaller(
        profile,
        name,
        normalizedType,
        resolvedJarPath,
        minecraft: resolvedMinecraft,
        isolated: isolated,
      );
      _instanceApplyStyledMotd(profile, name, force: true);
      return;
    }

    final instanceDir = _instanceDir(profile, name);
    final serverJar = p.join(instanceDir, 'server.jar');
    _replaceWithSymlink(serverJar, resolvedJarPath);

    _writeServerSource(
      instanceDir,
      fields: <String, String>{
        'type': normalizedType,
        'mc': ?resolvedMinecraft,
        'launch': 'jar',
        'jar': resolvedJarPath,
        if (isolated) 'isolated': 'true',
      },
    );
    if (normalizedType != 'velocity') {
      _instanceApplyStyledMotd(profile, name, force: true);
    }
  }

  Future<String> _importManagedLaunchJar(
    ConsumerProfile profile,
    String sourcePath,
  ) async {
    final String canonicalSource;
    try {
      canonicalSource = File(sourcePath).resolveSymbolicLinksSync();
    } on FileSystemException {
      throw _NativeCommandException(
        'Custom launch jar cannot be resolved: $sourcePath',
        2,
      );
    }
    if (!canonicalSource.toLowerCase().endsWith('.jar') ||
        FileSystemEntity.typeSync(canonicalSource, followLinks: false) !=
            FileSystemEntityType.file) {
      throw _NativeCommandException(
        'Custom launch jar must be a regular .jar file: $sourcePath',
        2,
      );
    }

    final String buildsPath = p.join(_consumerRoot(profile), 'builds');
    if (FileSystemEntity.typeSync(buildsPath, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw _NativeCommandException(
        'Consumer builds storage is not a real directory: $buildsPath',
        1,
      );
    }
    final String customPath = p.join(buildsPath, 'custom');
    final FileSystemEntityType customType = FileSystemEntity.typeSync(
      customPath,
      followLinks: false,
    );
    if (customType == FileSystemEntityType.notFound) {
      Directory(customPath).createSync();
    } else if (customType != FileSystemEntityType.directory) {
      throw _NativeCommandException(
        'Custom build storage is not a real directory: $customPath',
        1,
      );
    }

    final String digest = await _sha256FileStreamed(File(canonicalSource));
    final String destinationPath = p.join(customPath, '$digest.jar');
    final File destination = File(destinationPath);
    final FileSystemEntityType destinationType = FileSystemEntity.typeSync(
      destinationPath,
      followLinks: false,
    );
    if (destinationType == FileSystemEntityType.file) {
      if (await _sha256FileStreamed(destination) != digest) {
        throw _NativeCommandException(
          'Managed custom jar failed its content-address verification.',
          1,
        );
      }
      return destinationPath;
    }
    if (destinationType != FileSystemEntityType.notFound) {
      throw _NativeCommandException(
        'Managed custom jar destination is not a regular file.',
        1,
      );
    }

    final String temporaryPath = p.join(
      customPath,
      '.$digest.${_newPinSalt()}.part',
    );
    final File temporary = File(temporaryPath);
    try {
      temporary.createSync(exclusive: true);
      final IOSink output = temporary.openWrite(mode: FileMode.writeOnly);
      await File(canonicalSource).openRead().pipe(output);
      if (await _sha256FileStreamed(temporary) != digest) {
        throw _NativeCommandException(
          'Managed custom jar copy verification failed.',
          1,
        );
      }
      final FileSystemEntityType currentDestination = FileSystemEntity.typeSync(
        destinationPath,
        followLinks: false,
      );
      if (currentDestination == FileSystemEntityType.file) {
        if (await _sha256FileStreamed(destination) != digest) {
          throw _NativeCommandException(
            'Managed custom jar destination changed during import.',
            1,
          );
        }
        return destinationPath;
      }
      if (currentDestination != FileSystemEntityType.notFound) {
        throw _NativeCommandException(
          'Managed custom jar destination changed during import.',
          1,
        );
      }
      await temporary.rename(destinationPath);
      if (FileSystemEntity.typeSync(destinationPath, followLinks: false) !=
              FileSystemEntityType.file ||
          await _sha256FileStreamed(destination) != digest) {
        throw _NativeCommandException(
          'Managed custom jar failed final verification.',
          1,
        );
      }
      return destinationPath;
    } finally {
      if (FileSystemEntity.typeSync(temporaryPath, followLinks: false) ==
          FileSystemEntityType.file) {
        temporary.deleteSync();
      }
    }
  }

  Future<String> _sha256FileStreamed(File file) async {
    final Digest digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  bool _looksLikeInstallerJar(String path) {
    final paths = <String>{path};
    try {
      paths.add(File(path).resolveSymbolicLinksSync());
    } catch (_) {}

    for (final candidate in paths) {
      final lower = p.basename(candidate).toLowerCase();
      if (lower.contains('installer') && lower.endsWith('.jar')) {
        return true;
      }
    }
    return false;
  }

  Future<void> _serverCreateFromInstaller(
    ConsumerProfile profile,
    String instance,
    String type,
    String installerJarPath, {
    String? minecraft,
    bool isolated = false,
  }) async {
    final String javaExecutable = await _runtimeJavaPreflight(
      profile,
      instance,
      minecraft: minecraft,
    );
    final instanceDir = _instanceDir(profile, instance);
    final localInstaller = p.join(instanceDir, 'installer.jar');
    _replaceWithSymlink(localInstaller, File(installerJarPath).absolute.path);

    final CapturedResult result = await _processRunner.runCaptured(
      javaExecutable,
      <String>['-jar', localInstaller, '--installServer', '.'],
      workingDirectory: instanceDir,
    );
    if (result.exitCode != 0) {
      throw _NativeCommandException(
        'Failed to install $type server in $instance: ${result.stderr}',
        1,
      );
    }

    final argsRel = _findInstalledServerArgsFile(instanceDir);
    if (argsRel == null) {
      final String expected = Platform.isWindows
          ? 'win_args.txt'
          : 'unix_args.txt';
      throw _NativeCommandException(
        'Installer completed but no $expected was found for $instance',
        1,
      );
    }

    _writeServerSource(
      instanceDir,
      fields: <String, String>{
        'type': type,
        'mc': ?minecraft,
        'launch': 'argsfile',
        'args_file_rel': argsRel,
        'installer': File(installerJarPath).absolute.path,
        if (isolated) 'isolated': 'true',
      },
    );
  }

  String? _findInstalledServerArgsFile(String instanceDir) {
    final String argsFileName = Platform.isWindows
        ? 'win_args.txt'
        : 'unix_args.txt';
    final File launcher = File(
      p.join(instanceDir, Platform.isWindows ? 'run.bat' : 'run.sh'),
    );
    if (launcher.existsSync()) {
      final String text = launcher.readAsStringSync();
      final RegExpMatch? match = RegExp(
        '@([^\\s"\'`]*${RegExp.escape(argsFileName)})',
        caseSensitive: false,
      ).firstMatch(text);
      if (match != null) {
        final candidate = match.group(1);
        if (candidate != null && candidate.trim().isNotEmpty) {
          final String normalized = candidate.trim().replaceAll(
            Platform.isWindows ? '\\' : '/',
            p.separator,
          );
          final candidatePath = p.join(instanceDir, normalized);
          if (File(candidatePath).existsSync()) {
            return normalized;
          }
        }
      }
    }

    final candidates = <String>[];
    for (final entity in Directory(
      instanceDir,
    ).listSync(recursive: true, followLinks: false)) {
      if (entity is! File) {
        continue;
      }
      if (p.basename(entity.path).toLowerCase() == argsFileName.toLowerCase()) {
        candidates.add(p.relative(entity.path, from: instanceDir));
      }
    }
    if (candidates.isEmpty) {
      return null;
    }
    candidates.sort((a, b) => a.length.compareTo(b.length));
    return candidates.first;
  }

  /// With [resumeRestart] this is the relaunch after an in-game /restart.
  /// It only proceeds while the restart marker exists, so a stop or delete
  /// issued at any point before the new session starts cancels it.
  Future<void> _runtimeStart(
    ConsumerProfile profile,
    String? inputInstance,
    _NativeIoBuffer io, {
    bool resumeRestart = false,
  }) => profile == ConsumerProfile.plugin
      ? _withNetworkRuntimeStart(
          () => _runtimeStartUnlocked(
            profile,
            inputInstance,
            io,
            resumeRestart: resumeRestart,
          ),
        )
      : _runtimeStartUnlocked(
          profile,
          inputInstance,
          io,
          resumeRestart: resumeRestart,
        );

  Future<void> _runtimeStartUnlocked(
    ConsumerProfile profile,
    String? inputInstance,
    _NativeIoBuffer io, {
    bool resumeRestart = false,
  }) async {
    final instance = inputInstance?.trim().isNotEmpty == true
        ? inputInstance!.trim()
        : _currentInstance(profile);

    if (instance == null || instance.isEmpty) {
      throw _NativeCommandException('No active instance set', 2);
    }

    if (!_instanceExists(profile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }

    bool restartCancelled() {
      if (!resumeRestart || !_runtimeRestartCancelled(profile, instance)) {
        return false;
      }
      io.write('[INFO] Restart cancelled: $instance');
      return true;
    }

    if (restartCancelled()) return;

    _validateNetworkRuntime(profile, instance);
    final bool proxy = _instanceIsVelocity(profile, instance);
    final String javaExecutable = await _runtimeJavaPreflight(
      profile,
      instance,
    );

    final bool isolatedInstance = _instanceIsolated(profile, instance);
    if (!isolatedInstance) {
      _instanceEnsureSharedPluginOps(profile, instance, io: io);
    }
    _instanceEnsureRestartScript(profile, instance);

    if (!Platform.isWindows && !await _tmuxInstalled()) {
      throw _NativeCommandException(
        'tmux is required for runtime start/console. Install tmux and retry.',
        2,
      );
    }

    if (!proxy) await _runtimeEnsureDropinsWatcher(profile, instance, io);

    if (await _runtimeRunning(profile, instance, fresh: true)) {
      io.write('[WARN] Already running: $instance');
      return;
    }

    final _DropinSyncReport startupSync = proxy
        ? _syncVelocityDropinsInstance(
            profile,
            instance,
            clean: false,
            strict: false,
            preserveLocalChanges: true,
          )
        : _syncSubscribedDropinsInstance(
            profile,
            instance,
            clean: false,
            strict: false,
            preserveLocalChanges: true,
          );
    if (startupSync.copiedJars.isNotEmpty) {
      io.write(
        '[SYNC] Startup copied ${startupSync.copiedJars.length} jar(s) -> $instance',
      );
      io.write('[SYNC] ${startupSync.copiedJars.join(', ')}');
    }
    if (startupSync.failedJars.isNotEmpty) {
      for (final failed in startupSync.failedJars) {
        io.error('[WARN] Startup sync failed for $instance: $failed');
      }
    }
    if (startupSync.preservedJars.isNotEmpty) {
      io.error(
        '[WARN] Startup preserved locally modified jar(s) in $instance: ${startupSync.preservedJars.join(', ')}',
      );
      io.error(
        '[WARN] Run ${proxy ? 'network plugins-sync ${_networkMembership(profile, instance)}' : '${_isPluginConsumer(profile) ? 'plugins' : 'mods'} sync $instance'} to replace them from dropins.',
      );
    }

    // Port probing and property updates share one short critical section.
    // Keep the reservations until launch completes, while other servers start.
    final Set<int> reserved = await _runtimePortGate.run(() async {
      await _runtimePrepareInstancePort(profile, instance, io);
      _ensureRconConfigured(profile, instance);
      final int? rconPort = await _runtimePrepareRconPort(
        profile,
        instance,
        io,
      );
      final Set<int> ports = <int>{
        _instanceGetServerPort(profile, instance),
        ?rconPort,
      };
      _reservedRuntimePorts.addAll(ports);
      return ports;
    });
    try {
      final launch = _runtimeLaunchTarget(profile, instance);
      if (!File(launch.path).existsSync()) {
        throw _NativeCommandException(
          'No launch target found for instance: $instance (${launch.path})',
          2,
        );
      }

      // Re-checked last: a stop may have landed during the setup above.
      if (restartCancelled()) return;
      // A user start supersedes an earlier stop's cancel stamp.
      if (!resumeRestart) {
        File(_runtimeRestartCancelledFile(profile, instance)).deleteSyncSafe();
      }

      final runtimeDir = _runtimeDir(profile);
      Directory(runtimeDir).createSync(recursive: true);

      final logFile = File(_runtimeLogFile(profile, instance));
      logFile
        ..createSync(recursive: true)
        ..writeAsStringSync('');
      final settings = _runtimeSettingsLoad(profile, instance: instance);
      final launchWorkingDir = _runtimeLaunchWorkingDir(profile, instance);
      String? log4jPath;
      if (!proxy && settings.consoleLogFormat == 'minimal') {
        log4jPath = _ensureMinimalLog4jConfig(profile, instance, launch);
      }
      final javaCommandParts = <String>[
        javaExecutable,
        ..._javaArgsForLaunch(
          launch,
          settings,
          workingDirectory: launchWorkingDir,
          log4jConfigPath: log4jPath,
          proxy: proxy,
        ),
      ];

      if (Platform.isWindows) {
        await _runtimeStartWindowsHost(profile, instance, logFile, io);
        return;
      }

      final javaCommand = javaCommandParts.map(_shellQuote).join(' ');
      final serverPidFile = _runtimeServerPidFile(profile, instance);

      // DECAWM-off prevents tmux's pane from wrapping long server lines. The
      // log file is unaffected since this only touches the terminal renderer.
      final String wrapPrefix = settings.noLineWrap
          ? r'printf '
                "'\\033[?7l'"
                ' && '
          : '';
      final runScript =
          'cd ${_shellQuote(launchWorkingDir)} && '
          'printf "%s\\n" "\$\$" > ${_shellQuote(serverPidFile)} && '
          '$wrapPrefix'
          'exec $javaCommand';
      final tmuxSession = _tmuxSessionName(profile, instance);

      // The running check above removed any dead session. A session that
      // exists now belongs to a concurrent start, so new-session must fail
      // rather than kill it.
      File(_runtimeServerPidFile(profile, instance)).deleteSyncSafe();

      final logPathFormat = logFile.path
          .replaceAll('#', '##')
          .replaceAll('%', '%%');
      final startResult = await _runProcess('tmux', <String>[
        'new-session',
        '-d',
        '-P',
        '-F',
        '#{session_name}',
        '-s',
        tmuxSession,
        ..._tmuxDetachedSizeArgs(),
        'sh -lc ${_shellQuote(runScript)}',
        // Queue the pipe before tmux returns to its event loop and reads
        // the pane's first output, which can already contain the ready line.
        ';',
        'pipe-pane',
        '-o',
        '-t',
        _tmuxTarget(tmuxSession),
        'cat >> ${_shellQuote(logPathFormat)}',
      ]);
      _tmuxInvalidate();
      // new-session prints its name on success, even if pipe-pane then fails.
      if (startResult.exitCode != 0 &&
          startResult.stdout.toString().trim() != tmuxSession) {
        throw _NativeCommandException(
          'Failed to start runtime for $instance: ${startResult.stderr}',
          1,
        );
      }
      // A stop that landed after the last check saw no session to stop.
      if (restartCancelled()) {
        await _tmuxKillSession(tmuxSession);
        File(_runtimeServerPidFile(profile, instance)).deleteSyncSafe();
        return;
      }
      if (startResult.exitCode != 0) {
        io.error(
          '[WARN] Console output is not being captured; state stays "starting": $instance',
        );
      }

      await Future<void>.delayed(const Duration(milliseconds: 350));
      final running = await _tmuxSessionExists(tmuxSession);
      if (!running) {
        throw _NativeCommandException(
          'Failed to start runtime for $instance. Check log: ${logFile.path}',
          1,
        );
      }

      await _tmuxConfigureConsoleSession(tmuxSession);
      await _tmuxSetRuntimeUiLabel(tmuxSession, 'jvm-starting');

      // The relaunch happened; clear any pending-restart marker so state
      // reporting flips from "restarting" to "starting".
      File(_runtimeRestartPendingFile(profile, instance)).deleteSyncSafe();

      io.write('[OK] Runtime started: $instance');
      io.write('[INFO] tmux session: $tmuxSession');
      final serverPid = await _awaitRuntimeServerPid(profile, instance);
      if (serverPid != null) {
        await _tmuxSetRuntimeUiLabel(tmuxSession, 'jvm-$serverPid');
        io.write('[INFO] server pid: $serverPid');
      }
      io.write('[INFO] Log: ${logFile.path}');
    } finally {
      _reservedRuntimePorts.removeAll(reserved);
    }
  }

  Future<void> _runtimeStartWindowsHost(
    ConsumerProfile profile,
    String instance,
    File logFile,
    _NativeIoBuffer io,
  ) async {
    final String serverPidFile = _runtimeServerPidFile(profile, instance);
    File(serverPidFile).deleteSyncSafe();
    File(_runtimeHostPidFile(profile, instance)).deleteSyncSafe();
    File(_runtimeHostTokenFile(profile, instance)).deleteSyncSafe();
    File(_runtimeHostOwnerFile(profile, instance)).deleteSyncSafe();
    File(_runtimeInputFile(profile, instance)).deleteSyncSafe();

    final String ownerToken = _newPinSalt();
    final _SelfInvocation invocation = _selfInvocation(
      profile: profile,
      args: <String>['runtime', 'host', instance, ownerToken],
    );
    final int host = await startDetached(
      invocation.executable,
      invocation.arguments,
      workingDirectory: context.rootDir,
    );
    File(_runtimeHostPidFile(profile, instance))
      ..createSync(recursive: true)
      ..writeAsStringSync('$host\n');
    File(_runtimeHostTokenFile(profile, instance))
      ..createSync(recursive: true)
      ..writeAsStringSync('$ownerToken\n');

    int? serverPid;
    for (var attempt = 0; attempt < 40; attempt++) {
      serverPid = _readPid(serverPidFile);
      if (serverPid != null && await _pidRunning(serverPid)) {
        break;
      }
      if (!await _pidRunning(host)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (serverPid != null) {
      await Future<void>.delayed(const Duration(milliseconds: 350));
    }
    final bool hostOwned = await _runtimeWindowsHostOwned(profile, instance);
    if (serverPid == null || !hostOwned || !await _pidRunning(serverPid)) {
      if (!hostOwned) {
        File(_runtimeHostPidFile(profile, instance)).deleteSyncSafe();
        File(_runtimeHostTokenFile(profile, instance)).deleteSyncSafe();
        File(_runtimeHostOwnerFile(profile, instance)).deleteSyncSafe();
      }
      if (serverPid == null || !await _pidRunning(serverPid)) {
        File(serverPidFile).deleteSyncSafe();
      }
      throw _NativeCommandException(
        'Failed to start runtime for $instance. Check log: ${logFile.path}',
        1,
      );
    }

    File(_runtimeRestartPendingFile(profile, instance)).deleteSyncSafe();
    io.write('[OK] Runtime started: $instance');
    io.write('[INFO] mode: Windows background host');
    io.write('[INFO] server pid: $serverPid');
    io.write('[INFO] Log: ${logFile.path}');
  }

  Future<void> _runtimeWindowsHost(
    ConsumerProfile profile,
    String instance,
    String ownerToken,
  ) async {
    if (!RegExp(r'^[0-9a-f]{32,128}$').hasMatch(ownerToken)) {
      throw _NativeCommandException('Invalid Windows runtime owner token', 2);
    }
    final File logFile = File(_runtimeLogFile(profile, instance));
    logFile.createSync(recursive: true);
    final IOSink log = logFile.openWrite(mode: FileMode.append);
    Process? server;
    Timer? ownerHeartbeat;
    RuntimeInput? input;
    try {
      final File tokenFile = File(_runtimeHostTokenFile(profile, instance));
      final File hostPidFile = File(_runtimeHostPidFile(profile, instance));
      for (var attempt = 0; attempt < 40; attempt++) {
        if (tokenFile.existsSync() &&
            tokenFile.readAsStringSync().trim() == ownerToken &&
            _readPid(hostPidFile.path) == pid) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (!tokenFile.existsSync() ||
          tokenFile.readAsStringSync().trim() != ownerToken ||
          _readPid(hostPidFile.path) != pid) {
        throw _NativeCommandException(
          'Windows runtime ownership handshake failed',
          1,
        );
      }
      final File ownerFile = File(_runtimeHostOwnerFile(profile, instance));
      _writeWindowsOwnerHeartbeat(ownerFile, ownerToken);
      ownerHeartbeat = Timer.periodic(
        const Duration(seconds: 1),
        (_) => _writeWindowsOwnerHeartbeat(ownerFile, ownerToken),
      );
      final _LaunchTarget launch = _runtimeLaunchTarget(profile, instance);
      final _RuntimeSettingsData settings = _runtimeSettingsLoad(
        profile,
        instance: instance,
      );
      final String workingDirectory = _runtimeLaunchWorkingDir(
        profile,
        instance,
      );
      String? log4jPath;
      final bool proxy = _instanceIsVelocity(profile, instance);
      if (!proxy && settings.consoleLogFormat == 'minimal') {
        log4jPath = _ensureMinimalLog4jConfig(profile, instance, launch);
      }
      server = await Process.start(
        await _runtimeJavaPreflight(profile, instance),
        _javaArgsForLaunch(
          launch,
          settings,
          workingDirectory: workingDirectory,
          log4jConfigPath: log4jPath,
          proxy: proxy,
        ),
        workingDirectory: workingDirectory,
        runInShell: false,
      );
      File(_runtimeServerPidFile(profile, instance))
        ..createSync(recursive: true)
        ..writeAsStringSync('${server.pid}\n');

      final IOSink console = server.stdin;
      console.done.ignore();
      input = await RuntimeInput.start(
        token: ownerToken,
        onCommand: (String command) async {
          console.writeln(command);
          await console.flush();
        },
      );
      File(_runtimeInputFile(profile, instance))
        ..createSync(recursive: true)
        ..writeAsStringSync('${input.port}\n');

      final Future<void> stdoutDone = server.stdout.forEach(log.add);
      final Future<void> stderrDone = server.stderr.forEach(log.add);
      final int exitCode = await server.exitCode;
      await Future.wait<void>(<Future<void>>[stdoutDone, stderrDone]);
      log.writeln('[Multiplexor] Java exited with code $exitCode.');
    } catch (error, stackTrace) {
      log.writeln('[Multiplexor] Windows runtime host failed: $error');
      if (context.verbose) {
        log.writeln(stackTrace);
      }
      rethrow;
    } finally {
      ownerHeartbeat?.cancel();
      await input?.close();
      final int? recordedPid = _readPid(
        _runtimeServerPidFile(profile, instance),
      );
      await log.flush();
      await log.close();
      if (server == null || recordedPid == server.pid) {
        File(_runtimeServerPidFile(profile, instance)).deleteSyncSafe();
      }
      final File tokenFile = File(_runtimeHostTokenFile(profile, instance));
      if (tokenFile.existsSync() &&
          tokenFile.readAsStringSync().trim() == ownerToken) {
        File(_runtimeInputFile(profile, instance)).deleteSyncSafe();
        File(_runtimeHostPidFile(profile, instance)).deleteSyncSafe();
        File(_runtimeHostOwnerFile(profile, instance)).deleteSyncSafe();
        tokenFile.deleteSyncSafe();
      }
    }
  }

  String _runtimeInputFile(ConsumerProfile profile, String instance) =>
      p.join(_runtimeDir(profile), '$instance.input');

  Future<String?> _runtimeHostCommand(
    ConsumerProfile profile,
    String instance,
    String command,
  ) async {
    if (!await _runtimeWindowsHostOwned(profile, instance)) return null;
    final File endpoint = File(_runtimeInputFile(profile, instance));
    final File tokenFile = File(_runtimeHostTokenFile(profile, instance));
    if (!endpoint.existsSync() || !tokenFile.existsSync()) return null;
    final int? port = int.tryParse(endpoint.readAsStringSync().trim());
    if (port == null || port < 1 || port > 65535) return null;
    final bool sent = await RuntimeInput.send(
      port: port,
      token: tokenFile.readAsStringSync().trim(),
      command: command,
    );
    return sent ? '' : null;
  }

  Future<void> _runtimeWindowsRestartWorker(
    ConsumerProfile profile,
    String instance,
    String ownerToken,
    _NativeIoBuffer io,
  ) async {
    final File tokenFile = File(_runtimeRestartTokenFile(profile, instance));
    if (!RegExp(r'^[0-9a-f]{32,128}$').hasMatch(ownerToken) ||
        !tokenFile.existsSync() ||
        tokenFile.readAsStringSync().trim() != ownerToken) {
      throw _NativeCommandException('Invalid Windows restart owner token', 2);
    }
    io.write(
      '[INFO] ${DateTime.now().toIso8601String()} Restart requested for '
      '${profile.shortName}/$instance',
    );
    File(_runtimeRestartPendingFile(profile, instance))
      ..createSync(recursive: true)
      ..writeAsStringSync('${DateTime.now().toIso8601String()}\n');

    for (var attempt = 0; attempt < 180; attempt++) {
      if (!await _runtimeWindowsHostOwned(profile, instance)) {
        break;
      }
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    if (await _runtimeWindowsHostOwned(profile, instance)) {
      throw _NativeCommandException(
        'Timed out waiting for the previous Windows runtime host to exit',
        1,
      );
    }
    // A stop or delete clears the marker to cancel the relaunch; the pause
    // lets a stop that saw the host exit finish clearing it.
    await Future<void>.delayed(const Duration(seconds: 2));
    if (_runtimeRestartCancelled(profile, instance)) {
      io.write(
        '[INFO] ${DateTime.now().toIso8601String()} Restart cancelled for '
        '${profile.shortName}/$instance',
      );
      return;
    }
    await _runtimeStart(profile, instance, io, resumeRestart: true);
  }

  Future<void> _runtimeEnsureDropinsWatcher(
    ConsumerProfile profile,
    String instance,
    _NativeIoBuffer io,
  ) async {
    await boundedMap<String, void>(_instanceDropinSources(profile, instance), (
      String sourceKind,
    ) async {
      final ConsumerProfile sourceProfile = _dropinSourceProfile(
        profile,
        sourceKind,
      );
      final bool mods = sourceKind == 'mods';
      final String key = '${context.rootDir}:${sourceProfile.name}:$sourceKind';
      final Future<void>? pending = _startingWatchers[key];
      if (pending != null) return pending;
      final Future<void> start = _runtimeEnsureSourceWatcher(
        sourceProfile,
        mods,
        io,
      );
      _startingWatchers[key] = start;
      try {
        await start;
      } finally {
        _startingWatchers.remove(key);
      }
    });
  }

  Future<void> _runtimeEnsureSourceWatcher(
    ConsumerProfile profile,
    bool mods,
    _NativeIoBuffer io,
  ) async {
    try {
      final bool running = Platform.isWindows
          ? await _windowsWatcherOwned(profile, mods)
          : await _tmuxSessionExists(
              _pluginsWatchSessionName(profile, mods: mods),
            );
      if (!running) await _pluginsWatchStart(profile, io, mods: mods);
    } catch (error) {
      io.error(
        '[WARN] Could not auto-start ${mods ? 'mods' : 'plugins'} watcher: $error',
      );
    }
  }

  Future<void> _announceDropinSync(
    ConsumerProfile profile,
    String instance,
    int updatedCount,
  ) async {
    if (updatedCount <= 0) {
      return;
    }
    if (Platform.isWindows) {
      return;
    }
    final session = _tmuxSessionName(profile, instance);
    if (!await _tmuxSessionExists(session)) {
      return;
    }
    await _runProcess('tmux', <String>[
      'display-message',
      '-t',
      _tmuxTarget(session),
      'Dropins synced: $updatedCount jar update(s)',
    ]);
  }

  Future<void> _runtimeConsole(
    ConsumerProfile profile,
    String? inputInstance,
    _NativeIoBuffer io,
  ) async {
    String? instance = inputInstance?.trim().isNotEmpty == true
        ? inputInstance!.trim()
        : null;

    if (instance == null) {
      final running = await _runtimeListRunning(profile);
      if (running.length == 1) {
        instance = running.first;
        io.write('[INFO] One running server detected: $instance');
      }
    }

    instance ??= _currentInstance(profile);

    if (instance == null || instance.isEmpty) {
      final running = await _runtimeListRunning(profile);
      if (running.length > 1) {
        throw _NativeCommandException(
          'Multiple servers are running. Use: runtime console <instance>',
          2,
        );
      }
      throw _NativeCommandException('No active instance set', 2);
    }

    if (!_instanceExists(profile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }

    if (Platform.isWindows) {
      if (!await _runtimeRunning(profile, instance)) {
        io.write('[INFO] Runtime is not running. Starting $instance...');
        await _runtimeStart(profile, instance, io);
      }
      await _runtimeNativeConsoles(profile, <String>[instance], io);
      return;
    }

    if (!await _tmuxInstalled()) {
      throw _NativeCommandException(
        'tmux is required for runtime start/console. Install tmux and retry.',
        2,
      );
    }

    final tmuxSession = _tmuxSessionName(profile, instance);
    if (!await _runtimeRunning(profile, instance, fresh: true)) {
      io.write('[INFO] Runtime is not running. Starting $instance...');
      await _runtimeStart(profile, instance, io);
      if (!await _tmuxSessionExists(tmuxSession)) {
        throw _NativeCommandException(
          'Failed to start tmux session for $instance',
          1,
        );
      }
    }

    await _runtimeAttachTmux(profile, instance, io);
  }

  Future<void> _runtimeConsoles(
    ConsumerProfile profile,
    _NativeIoBuffer io, {
    required String layout,
  }) async {
    if (Platform.isWindows) {
      final List<String> running = await _runtimeListRunning(profile);
      if (running.isEmpty) {
        io.write('[WARN] No running servers.');
        return;
      }
      running.sort();
      await _runtimeNativeConsoles(
        profile,
        running,
        io,
        lateral: layout == 'lateral',
      );
      return;
    }
    if (!await _tmuxInstalled()) {
      throw _NativeCommandException(
        'tmux is required for runtime consoles. Install tmux and retry.',
        2,
      );
    }

    final running = await _runtimeListRunning(profile);
    if (running.isEmpty) {
      io.write('[WARN] No running servers.');
      return;
    }
    running.sort();

    final layoutName = switch (layout) {
      'lateral' => 'even-horizontal',
      _ => 'tiled',
    };

    final session = _allConsolesSessionName(profile);
    if (await _tmuxSessionExists(session)) {
      await _tmuxKillSession(session);
    }

    String paneCommandFor(String instance) {
      final port = _instanceGetServerPort(profile, instance);
      final String target = _tmuxTarget(_tmuxSessionName(profile, instance));
      final heading = '=== $instance (port $port) ===';
      final missingMessage = 'Session not available: $instance';
      return 'printf %s\\n ${_shellQuote(heading)}; '
          'if tmux has-session -t ${_shellQuote(target)} 2>/dev/null; then '
          // A nested attach must reach the server hosting this pane.
          'exec env -u TMUX tmux -S "\${TMUX%%,*}" '
          'attach-session -t ${_shellQuote(target)}; '
          'else '
          'echo ${_shellQuote(missingMessage)}; '
          'exec sh; '
          'fi';
    }

    // Pane ids, not indexes: pane-base-index may start at 1.
    final List<String> panes = <String>[];
    final create = await _runProcess('tmux', <String>[
      'new-session',
      '-d',
      '-s',
      session,
      '-P',
      '-F',
      '#{pane_id}',
      ..._tmuxDetachedSizeArgs(),
      'sh -lc ${_shellQuote(paneCommandFor(running.first))}',
    ]);
    _tmuxInvalidate();
    if (create.exitCode != 0) {
      throw _NativeCommandException(
        'Failed to open all consoles view: ${create.stderr}',
        1,
      );
    }
    panes.add(create.stdout.toString().trim());

    try {
      for (final String instance in running.skip(1)) {
        final split = await _runProcess('tmux', <String>[
          'split-window',
          '-t',
          _tmuxTarget(session),
          '-P',
          '-F',
          '#{pane_id}',
          'sh -lc ${_shellQuote(paneCommandFor(instance))}',
        ]);
        if (split.exitCode != 0) {
          throw _NativeCommandException(
            'Failed to add pane for $instance: ${split.stderr}',
            1,
          );
        }
        panes.add(split.stdout.toString().trim());
        await _runProcess('tmux', <String>[
          'select-layout',
          '-t',
          _tmuxTarget(session),
          layoutName,
        ]);
      }
      await _runProcess('tmux', <String>[
        'select-layout',
        '-t',
        _tmuxTarget(session),
        layoutName,
      ]);

      await _tmuxConfigureConsoleSession(session);
      for (final List<String> option in <List<String>>[
        <String>['pane-border-status', 'top'],
        <String>['pane-border-format', '#{pane_title}'],
      ]) {
        await _runProcess('tmux', <String>[
          'set-window-option',
          '-t',
          _tmuxTarget(session),
          ...option,
        ]);
      }
      await _runProcess('tmux', <String>[
        'set-option',
        '-t',
        _tmuxTarget(session),
        '@multiplexor-panes',
        'on',
      ]);
      for (var i = 0; i < running.length; i++) {
        final instance = running[i];
        final title =
            '$instance : ${_instanceGetServerPort(profile, instance)}';
        await _runProcess('tmux', <String>[
          'select-pane',
          '-t',
          panes[i],
          '-T',
          title,
        ]);
      }

      final layoutLabel = layout == 'lateral' ? 'lateral' : 'grid';
      io.write(
        'All Consoles ($layoutLabel): ${running.length} running server(s)',
      );
      io.write('Navigate panes: Left/Right arrows. Type in the focused pane.');
      io.write('Complete: Tab (server-native when supported).');
      io.write('Scroll: mouse wheel. Drag-select text to copy it.');
      io.write('Detach: Esc (or Ctrl+B then D). Servers keep running.');

      final int exit = await _tmuxAttachConsole(
        session,
        panes: true,
        transient: true,
      );
      if (exit != 0) {
        io.error(
          '[ERROR] Failed to attach all consoles view (tmux exit=$exit).',
        );
      }
    } finally {
      // Covers a failure before the attach, which kills it otherwise.
      await _tmuxKillSession(session);
    }
  }

  Future<void> _runtimeNativeConsoles(
    ConsumerProfile profile,
    List<String> instances,
    _NativeIoBuffer io, {
    bool lateral = false,
  }) async {
    final List<NativeConsoleTarget> targets = <NativeConsoleTarget>[
      for (final String instance in instances)
        NativeConsoleTarget(
          name: instance,
          port: _instanceGetServerPort(profile, instance),
          logPath: _runtimeLogFile(profile, instance),
        ),
    ];
    if (!io.stream || !TermIo.instance.hasTerminal) {
      for (final NativeConsoleTarget target in targets) {
        io.write('${target.name}\t${target.logPath}');
      }
      io.write('[INFO] Open an interactive terminal to view live consoles.');
      return;
    }
    await NativeConsoleTerminal(
      targets: targets,
      lateral: lateral,
      sendCommand: (NativeConsoleTarget target, String command) =>
          _runtimeHostCommand(profile, target.name, command),
    ).run();
  }

  Future<void> _runtimeAttachTmux(
    ConsumerProfile profile,
    String instance,
    _NativeIoBuffer io,
  ) async {
    final tmuxSession = _tmuxSessionName(profile, instance);
    if (!await _tmuxSessionExists(tmuxSession)) {
      throw _NativeCommandException('No running tmux session for $instance', 2);
    }

    await _tmuxConfigureConsoleSession(tmuxSession);

    io.write('Server Console: $instance');
    io.write('Detach: Esc (or Ctrl+B then D). The server keeps running.');
    io.write('Complete: Tab (server-native when supported).');
    io.write('Scroll: mouse wheel. Drag-select text to copy it.');

    final int exit = await _tmuxAttachConsole(tmuxSession, panes: false);
    if (exit != 0) {
      io.error(
        '[ERROR] Failed to attach console for $instance (tmux exit=$exit).',
      );
    }
    io.write('Server console exited with code $exit');
  }

  /// Root-table keys for console sessions. Each one acts only in sessions
  /// carrying its option and passes the key through everywhere else, so the
  /// user's other tmux sessions keep their keys. Esc returns a client that
  /// was switched here (Multiplexor running inside tmux) and detaches one
  /// that attached.
  static const Map<String, List<String>> _tmuxConsoleKeys =
      <String, List<String>>{
        'Escape': <String>[
          'if-shell',
          '-F',
          '#{@multiplexor-console}',
          "if-shell -F '#{client_last_session}' 'switch-client -l' "
              'detach-client',
          'send-keys Escape',
        ],
        'Left': <String>[
          'if-shell',
          '-F',
          '#{@multiplexor-panes}',
          'select-pane -L',
          'send-keys Left',
        ],
        'Right': <String>[
          'if-shell',
          '-F',
          '#{@multiplexor-panes}',
          'select-pane -R',
          'send-keys Right',
        ],
      };

  /// Attaches (or, inside tmux, switches) to [session] and returns once the
  /// user leaves it. The console key bindings live only for that span and
  /// are dropped on every exit path, including hangup and terminate, which
  /// release them synchronously because exit() follows at once.
  ///
  /// A [transient] view is killed before the release: its panes hold nested
  /// clients in console sessions, which would otherwise keep the keys bound.
  Future<int> _tmuxAttachConsole(
    String session, {
    required bool panes,
    bool transient = false,
  }) async {
    final List<String> keys = await _tmuxBindConsoleKeys(panes: panes);
    // Nested clients outlive kill-session briefly; their ttys are the panes'.
    final Set<String> viewTtys = transient
        ? await _tmuxPaneTtys(session)
        : const <String>{};
    final void Function() removeHook = TermIo.instance.addSignalExitHook(() {
      if (transient) {
        _runTmuxSync(<String>['kill-session', '-t', _tmuxTarget(session)]);
      }
      _tmuxReleaseConsoleKeysSync(keys, viewTtys);
    });
    final List<StreamSubscription<ProcessSignal>> guards =
        <StreamSubscription<ProcessSignal>>[
          for (final (ProcessSignal signal, int code) in <(ProcessSignal, int)>[
            (ProcessSignal.sighup, 129),
            (ProcessSignal.sigterm, 143),
          ])
            signal.watch().listen((ProcessSignal _) {
              TermIo.instance.runSignalExitHooks();
              exit(code);
            }),
        ];
    try {
      if (_insideDefaultTmux()) {
        return await _tmuxSwitchToConsole(session);
      }
      final Process attach = await Process.start(
        'tmux',
        <String>['attach-session', '-t', _tmuxTarget(session)],
        environment: _terminalAttachEnv(),
        includeParentEnvironment: false,
        mode: ProcessStartMode.inheritStdio,
      );
      return await attach.exitCode;
    } finally {
      for (final StreamSubscription<ProcessSignal> guard in guards) {
        await guard.cancel();
      }
      removeHook();
      if (transient) await _tmuxKillSession(session);
      await _tmuxReleaseConsoleKeys(keys, ignoredTtys: viewTtys);
    }
  }

  Future<Set<String>> _tmuxPaneTtys(String session) async {
    final ProcessResult listed = await _runProcess('tmux', <String>[
      'list-panes',
      '-s',
      '-t',
      _tmuxTarget(session),
      '-F',
      '#{pane_tty}',
    ]);
    if (listed.exitCode != 0) return const <String>{};
    return <String>{
      for (final String line in listed.stdout.toString().split('\n'))
        if (line.trim().isNotEmpty) line.trim(),
    };
  }

  /// A nested attach is refused inside tmux, so the current client switches
  /// to [session] instead. Polls until that client leaves it, mirroring how
  /// an attach blocks until detach.
  Future<int> _tmuxSwitchToConsole(String session) async {
    final ProcessResult current = await _runProcess('tmux', <String>[
      'display-message',
      '-p',
      '#{client_name}',
    ]);
    final String client = current.stdout.toString().trim();
    if (current.exitCode != 0 || client.isEmpty) {
      return current.exitCode == 0 ? 1 : current.exitCode;
    }
    final ProcessResult switched = await _runProcess('tmux', <String>[
      'switch-client',
      '-c',
      client,
      '-t',
      _tmuxTarget(session),
    ]);
    if (switched.exitCode != 0) return switched.exitCode;
    while (true) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final ProcessResult where = await _runProcess('tmux', <String>[
        'display-message',
        '-p',
        '-c',
        client,
        '#{session_name}',
      ]);
      if (where.exitCode != 0 || where.stdout.toString().trim() != session) {
        return 0;
      }
    }
  }

  /// Binds the console keys that are free. A user's own binding for a key
  /// is left alone; an earlier Multiplexor binding is refreshed.
  Future<List<String>> _tmuxBindConsoleKeys({required bool panes}) async {
    final ProcessResult listed = await _runProcess('tmux', <String>[
      'list-keys',
      '-T',
      'root',
    ]);
    final String existing = listed.exitCode == 0
        ? listed.stdout.toString()
        : '';
    final List<String> bound = <String>[];
    for (final MapEntry<String, List<String>> binding
        in _tmuxConsoleKeys.entries) {
      if (!panes && binding.key != 'Escape') continue;
      final RegExpMatch? current = RegExp(
        '^bind-key\\s+(?:-r\\s+)?-T\\s+root\\s+${binding.key}\\s+(.*)\$',
        multiLine: true,
      ).firstMatch(existing);
      if (current != null && !current.group(1)!.contains('@multiplexor-')) {
        continue;
      }
      final ProcessResult bind = await _runProcess('tmux', <String>[
        'bind-key',
        '-T',
        'root',
        binding.key,
        ...binding.value,
      ]);
      if (bind.exitCode == 0) bound.add(binding.key);
    }
    return bound;
  }

  /// Unbinds [keys] once no client sits in a console session, so a second
  /// Multiplexor console still attached keeps its keys. Clients on
  /// [ignoredTtys] belong to a view being torn down and do not count.
  Future<void> _tmuxReleaseConsoleKeys(
    List<String> keys, {
    Set<String> ignoredTtys = const <String>{},
  }) async {
    if (keys.isEmpty) return;
    final ProcessResult clients = await _runProcess(
      'tmux',
      _tmuxConsoleClientsArgs,
    );
    if (_tmuxConsoleClientsRemain(clients, ignoredTtys)) return;
    for (final String key in keys) {
      await _runProcess('tmux', <String>['unbind-key', '-T', 'root', key]);
    }
  }

  void _tmuxReleaseConsoleKeysSync(List<String> keys, Set<String> ignoredTtys) {
    if (keys.isEmpty) return;
    if (_tmuxConsoleClientsRemain(
      _runTmuxSync(_tmuxConsoleClientsArgs),
      ignoredTtys,
    )) {
      return;
    }
    for (final String key in keys) {
      _runTmuxSync(<String>['unbind-key', '-T', 'root', key]);
    }
  }

  static const List<String> _tmuxConsoleClientsArgs = <String>[
    'list-clients',
    '-F',
    '#{client_tty}\t#{@multiplexor-console}',
  ];

  static bool _tmuxConsoleClientsRemain(
    ProcessResult clients,
    Set<String> ignoredTtys,
  ) {
    if (clients.exitCode != 0) return false;
    for (final String line in clients.stdout.toString().split('\n')) {
      final List<String> fields = line.trim().split('\t');
      if (fields.length == 2 &&
          fields.last == 'on' &&
          !ignoredTtys.contains(fields.first)) {
        return true;
      }
    }
    return false;
  }

  Future<void> _tmuxConfigureConsoleSession(String tmuxSession) async {
    final String target = _tmuxTarget(tmuxSession);
    final commands = <List<String>>[
      <String>['set-option', '-t', target, 'mouse', 'on'],
      <String>['set-option', '-t', target, 'history-limit', '200000'],
      <String>['set-option', '-t', target, '@multiplexor-console', 'on'],
      <String>['set-window-option', '-t', target, 'mode-keys', 'vi'],
      <String>['set-window-option', '-t', target, 'automatic-rename', 'off'],
      <String>['set-window-option', '-t', target, 'allow-rename', 'off'],
      <String>['set-window-option', '-t', target, 'window-size', 'latest'],
      <String>['set-window-option', '-t', target, 'aggressive-resize', 'on'],
    ];
    for (final args in commands) {
      var ok = false;
      for (var attempt = 0; attempt < 5; attempt++) {
        final result = await _runProcess('tmux', args);
        if (result.exitCode == 0) {
          ok = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (!ok) {
        return;
      }
    }
    await _tmuxConfigureClipboardIntegration();
  }

  String? _clipboardCommand;
  bool _clipboardCommandResolved = false;

  Future<String?> _resolveClipboardCommand() async {
    if (_clipboardCommandResolved) {
      return _clipboardCommand;
    }
    _clipboardCommandResolved = true;
    const candidates = <List<String>>[
      <String>['pbcopy'],
      <String>['wl-copy'],
      <String>['xclip', '-selection', 'clipboard', '-in'],
      <String>['xsel', '--clipboard', '--input'],
    ];
    for (final candidate in candidates) {
      final result = await _runProcess('sh', <String>[
        '-c',
        'command -v ${candidate.first}',
      ]);
      if (result.exitCode == 0) {
        _clipboardCommand = candidate.join(' ');
        return _clipboardCommand;
      }
    }
    return null;
  }

  /// Makes mouse drag-select copy straight to the system clipboard, so
  /// click-and-drag in a console behaves like a normal terminal.
  Future<void> _tmuxConfigureClipboardIntegration() async {
    await _runProcess('tmux', <String>[
      'set-option',
      '-s',
      'set-clipboard',
      'on',
    ]);
    final clipboard = await _resolveClipboardCommand();
    final copyAction = clipboard == null
        ? <String>['send-keys', '-X', 'copy-selection-and-cancel']
        : <String>['send-keys', '-X', 'copy-pipe-and-cancel', clipboard];
    for (final table in <String>['copy-mode', 'copy-mode-vi']) {
      await _runProcess('tmux', <String>[
        'bind-key',
        '-T',
        table,
        'MouseDragEnd1Pane',
        ...copyAction,
      ]);
    }
  }

  Future<void> _tmuxSetRuntimeUiLabel(String tmuxSession, String label) async {
    final commands = <List<String>>[
      <String>['rename-window', '-t', _tmuxTarget(tmuxSession), label],
      <String>['select-pane', '-t', _tmuxTarget(tmuxSession), '-T', label],
    ];
    for (final args in commands) {
      for (var attempt = 0; attempt < 5; attempt++) {
        final result = await _runProcess('tmux', args);
        if (result.exitCode == 0) {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  List<String> _tmuxDetachedSizeArgs() {
    var cols = 220;
    var rows = 60;

    final envCols = int.tryParse(
      (Platform.environment['COLUMNS'] ?? '').trim(),
    );
    final envRows = int.tryParse((Platform.environment['LINES'] ?? '').trim());
    if (envCols != null && envCols > 0) {
      cols = envCols;
    }
    if (envRows != null && envRows > 0) {
      rows = envRows;
    }

    if (stdout.hasTerminal) {
      final terminalCols = stdout.terminalColumns;
      final terminalRows = stdout.terminalLines;
      if (terminalCols > 0) {
        cols = terminalCols;
      }
      if (terminalRows > 0) {
        rows = terminalRows;
      }
    }

    if (cols < 160) {
      cols = 160;
    }
    if (cols > 500) {
      cols = 500;
    }
    if (rows < 40) {
      rows = 40;
    }
    if (rows > 200) {
      rows = 200;
    }

    return <String>['-x', '$cols', '-y', '$rows'];
  }

  /// The full environment for an attach, minus a TMUX that would refuse it
  /// as nested or point it at another server.
  Map<String, String> _terminalAttachEnv() {
    final Map<String, String> env = Map<String, String>.from(
      Platform.environment,
    )..remove('TMUX');
    final String term = (env['TERM'] ?? '').trim().toLowerCase();
    if (term.isEmpty || term == 'dumb') {
      env['TERM'] = 'xterm-256color';
    }
    return env;
  }

  Future<void> _runtimeForceStop(
    ConsumerProfile profile,
    String? inputInstance,
    _NativeIoBuffer io,
  ) async {
    final instance = inputInstance?.trim().isNotEmpty == true
        ? inputInstance!.trim()
        : _currentInstance(profile);

    if (instance == null || instance.isEmpty) {
      throw _NativeCommandException('No active instance set', 2);
    }

    _runtimeCancelRestart(profile, instance);
    var stopped = false;

    if (Platform.isWindows) {
      final int? hostPid = _readPid(_runtimeHostPidFile(profile, instance));
      if (hostPid != null && await _pidRunning(hostPid)) {
        if (!await _runtimeWindowsHostOwned(profile, instance)) {
          throw _NativeCommandException(
            'Refusing to stop unverified Windows runtime host pid $hostPid. '
            'The ownership files were preserved for inspection.',
            1,
          );
        }
        if (!await _killWindowsProcessTree(hostPid)) {
          throw _NativeCommandException(
            'Failed to stop Windows runtime host pid $hostPid. '
            'The ownership files were preserved for retry.',
            1,
          );
        }
        stopped = true;
      } else {
        final int? unownedServerPid = _readPid(
          _runtimeServerPidFile(profile, instance),
        );
        if (unownedServerPid != null && await _pidRunning(unownedServerPid)) {
          throw _NativeCommandException(
            'Refusing to stop unowned Windows server pid $unownedServerPid. '
            'Restart Multiplexor after verifying the process manually.',
            1,
          );
        }
      }
      File(_runtimeHostPidFile(profile, instance)).deleteSyncSafe();
      File(_runtimeHostTokenFile(profile, instance)).deleteSyncSafe();
      File(_runtimeHostOwnerFile(profile, instance)).deleteSyncSafe();
      File(_runtimeInputFile(profile, instance)).deleteSyncSafe();
      File(_runtimeServerPidFile(profile, instance)).deleteSyncSafe();
      io.write(
        stopped
            ? '[OK] Runtime stopped: $instance'
            : '[WARN] Runtime stopped: $instance',
      );
      return;
    }

    // Kill the JVM before its session so tmux's hangup cannot start a slow
    // shutdown first. Only a verified pid is signalled.
    final String tmuxSession = _tmuxSessionName(profile, instance);
    final int? serverPid = _readPid(_runtimeServerPidFile(profile, instance));
    if (serverPid != null && await _pidRunning(serverPid)) {
      if (await _runtimeOwnsPid(profile, instance, serverPid)) {
        Process.killPid(serverPid, ProcessSignal.sigkill);
        stopped = true;
      } else {
        io.error(
          '[WARN] Not signalling pid $serverPid: it is not the Java process of $instance',
        );
      }
    }
    if (await _tmuxSessionExists(tmuxSession) &&
        await _tmuxKillSession(tmuxSession)) {
      stopped = true;
    }
    File(_runtimeServerPidFile(profile, instance)).deleteSyncSafe();

    if (stopped) {
      io.write('[OK] Runtime stopped: $instance');
    } else {
      io.write('[WARN] Runtime stopped: $instance');
    }
  }

  /// Asks the server to stop through its console and waits for the JVM to
  /// exit: up to [localRuntimeStopTimeout] before forcing it, or with
  /// [graceful] up to [localRuntimeGracefulStopTimeout] without ever forcing.
  Future<void> _runtimeStop(
    ConsumerProfile profile,
    String? inputInstance,
    _NativeIoBuffer io, {
    bool graceful = false,
  }) async {
    final String? instance = inputInstance?.trim().isNotEmpty == true
        ? inputInstance!.trim()
        : _currentInstance(profile);

    if (instance == null || instance.isEmpty) {
      throw _NativeCommandException('No active instance set', 2);
    }

    final bool restartPending = File(
      _runtimeRestartPendingFile(profile, instance),
    ).existsSync();
    _runtimeCancelRestart(profile, instance);

    final String tmuxSession = _tmuxSessionName(profile, instance);
    if (!Platform.isWindows &&
        !await _runtimeRunning(profile, instance, fresh: true)) {
      io.write(
        restartPending
            ? '[OK] Runtime not running: $instance (pending restart cancelled)'
            : '[OK] Runtime not running: $instance',
      );
      return;
    }

    final Set<int> pids = <int>{
      if (Platform.isWindows)
        ?_readPid(_runtimeServerPidFile(profile, instance)),
      if (Platform.isWindows) ?_readPid(_runtimeHostPidFile(profile, instance)),
    };
    final Duration timeout = graceful
        ? localRuntimeGracefulStopTimeout
        : localRuntimeStopTimeout;
    final String limit = timeout.inSeconds < 120
        ? '${timeout.inSeconds}s'
        : '${timeout.inMinutes}m';
    final Stopwatch waited = Stopwatch()..start();
    bool noticed = false;
    bool asked = false;
    String failure() =>
        asked ? 'did not exit within $limit' : 'did not take the stop command';
    final bool exited;
    try {
      exited = await stopRuntime(
        timeout: timeout,
        allowForce: !graceful,
        pollInterval: const Duration(milliseconds: 250),
        requestStop: () async {
          final String command = _instanceIsVelocity(profile, instance)
              ? 'end'
              : 'stop';
          if (Platform.isWindows) {
            if (pids.isEmpty) return;
            if (await _runtimeHostCommand(profile, instance, command) != null ||
                await _instanceSendRconCommand(profile, instance, command)) {
              asked = true;
              return;
            }
            throw TimeoutException('The console did not accept "$command"');
          }
          if (await _tmuxType(tmuxSession, command)) {
            asked = true;
            return;
          }
          // The JVM saves on SIGTERM too, but only a verified pid is signalled.
          final int? serverPid = _readPid(
            _runtimeServerPidFile(profile, instance),
          );
          if (serverPid != null &&
              await _runtimeOwnsPid(profile, instance, serverPid)) {
            Process.killPid(serverPid, ProcessSignal.sigterm);
            asked = true;
            return;
          }
          throw TimeoutException('The console did not accept "$command"');
        },
        isStopped: () async {
          if (!noticed && waited.elapsed >= localRuntimeStopNotice) {
            noticed = true;
            io.write(
              '[INFO] Waiting for $instance to save and exit (up to $limit)',
            );
          }
          if (Platform.isWindows) {
            for (final int pid in pids) {
              if (await _pidRunning(pid)) return false;
            }
            return true;
          }
          final _TmuxSnapshot snapshot = await _tmuxSessions(fresh: true);
          if (snapshot.error != null ||
              (snapshot.sessions[tmuxSession]?.live ?? false)) {
            return false;
          }
          // A JVM outside the visible tmux server was sent SIGTERM instead.
          return await _runtimeVerifiedPid(profile, instance) == null;
        },
        forceStop: () async {
          final int? serverPid = Platform.isWindows
              ? null
              : await _runtimeVerifiedPid(profile, instance);
          if (serverPid == null) {
            io.write('[WARN] $instance ${failure()}; forcing it');
            await _runtimeForceStop(profile, instance, io);
            return;
          }
          io.write(
            '[WARN] $instance ${failure()}; sent SIGTERM so '
            'it saves, killing it in ${localRuntimeTermGrace.inSeconds}s',
          );
          final bool saved = await terminateBeforeKill(
            terminate: () => Process.killPid(serverPid, ProcessSignal.sigterm),
            exited: () async => !await _pidRunning(serverPid),
            kill: () async {
              io.write('[WARN] $instance ignored SIGTERM; killing it');
              await _runtimeForceStop(profile, instance, io);
            },
          );
          if (!saved) return;
          _runtimeCancelRestart(profile, instance);
          if (await _tmuxSessionExists(tmuxSession)) {
            await _tmuxKillSession(tmuxSession);
          }
          File(_runtimeServerPidFile(profile, instance)).deleteSyncSafe();
          io.write('[OK] Runtime stopped (SIGTERM): $instance');
        },
      );
    } on TimeoutException {
      throw _NativeCommandException(
        '$instance ${failure()} and was not killed. '
        'Force it with: runtime stop $instance --force',
        1,
      );
    }
    if (!exited) return;

    // The restart script runs during JVM shutdown and may have just written
    // the marker again; the stamp also covers one it writes after this.
    _runtimeCancelRestart(profile, instance);
    if (!Platform.isWindows && await _tmuxSessionExists(tmuxSession)) {
      await _tmuxKillSession(tmuxSession);
    }
    File(_runtimeServerPidFile(profile, instance)).deleteSyncSafe();
    io.write('[OK] Runtime stopped (graceful): $instance');
  }

  /// The instance's JVM pid when its pid file names a live process that
  /// passes [_runtimeOwnsPid], otherwise null.
  Future<int?> _runtimeVerifiedPid(
    ConsumerProfile profile,
    String instance,
  ) async {
    final int? pid = _readPid(_runtimeServerPidFile(profile, instance));
    if (pid == null ||
        !await _pidRunning(pid) ||
        !await _runtimeOwnsPid(profile, instance, pid)) {
      return null;
    }
    return pid;
  }

  /// Whether [pid] is this instance's JVM: a `java` executable running in
  /// the instance directory. Guards every signal against a stale pid file
  /// whose number now belongs to another process. Windows ownership is
  /// proven by the host token instead.
  Future<bool> _runtimeOwnsPid(
    ConsumerProfile profile,
    String instance,
    int pid,
  ) async {
    if (Platform.isWindows) return true;
    try {
      // busybox ps has no -p/-o, so Linux reads /proc instead.
      final String comm;
      if (Platform.isLinux) {
        try {
          comm = File('/proc/$pid/comm').readAsStringSync().trim();
        } on FileSystemException {
          return false;
        }
      } else {
        final ProcessResult listed = await Process.run('ps', <String>[
          '-p',
          '$pid',
          '-o',
          'comm=',
        ]);
        if (listed.exitCode != 0) return false;
        comm = p.basename(listed.stdout.toString().trim());
      }
      if (comm != 'java') return false;
      final Set<String> directories = <String>{
        for (final String path in <String>[
          _instanceDir(profile, instance),
          _runtimeLaunchWorkingDir(profile, instance),
        ])
          ?_tryResolveRealPath(path),
      };
      String? cwd;
      if (Platform.isLinux) {
        cwd = _tryResolveRealPath('/proc/$pid/cwd');
      } else {
        final ProcessResult lsof = await Process.run('lsof', <String>[
          '-a',
          '-p',
          '$pid',
          '-d',
          'cwd',
          '-Fn',
        ]);
        for (final String line in lsof.stdout.toString().split('\n')) {
          if (line.startsWith('n')) cwd = line.substring(1).trim();
        }
      }
      if (cwd != null) return directories.contains(cwd);
      final String commandLine;
      if (Platform.isLinux) {
        try {
          commandLine = File(
            '/proc/$pid/cmdline',
          ).readAsStringSync().replaceAll('\u0000', ' ');
        } on FileSystemException {
          return false;
        }
      } else {
        commandLine = (await Process.run('ps', <String>[
          '-p',
          '$pid',
          '-ww',
          '-o',
          'args=',
        ])).stdout.toString();
      }
      return directories.any(commandLine.contains);
    } on ProcessException {
      return false;
    }
  }

  Future<void> _runtimeStatus(
    ConsumerProfile profile,
    String? inputInstance,
    _NativeIoBuffer io,
  ) async {
    final instance = inputInstance?.trim().isNotEmpty == true
        ? inputInstance!.trim()
        : _currentInstance(profile);

    if (instance == null || instance.isEmpty) {
      throw _NativeCommandException('No active instance set', 2);
    }

    if (!_instanceExists(profile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }

    final bool running = await _runtimeRunning(profile, instance, fresh: true);
    final int? serverPid = running
        ? _readPid(_runtimeServerPidFile(profile, instance))
        : null;
    if (running) {
      io.write('[OK] Runtime running: $instance');
    } else {
      io.write('[WARN] Runtime stopped: $instance');
    }

    final String mode = !running
        ? 'stopped'
        : Platform.isWindows
        ? 'background'
        : 'tmux';
    final state = await _runtimeStateOf(profile, instance);
    io.write('state:        ${state.name}');
    io.write('mode:         $mode');
    io.write(
      'tmux session: ${mode == 'tmux' ? _tmuxSessionName(profile, instance) : 'none'}',
    );
    io.write('server port:  ${_instanceGetServerPort(profile, instance)}');
    io.write('server pid:   ${serverPid ?? 'none'}');
    io.write('log:          ${_runtimeLogFile(profile, instance)}');
  }

  /// Shows live stats (player counts, version, CPU, memory, uptime) for
  /// running servers.
  ///
  /// With no [inputInstance], scans every consumer for running instances so
  /// the user sees all live servers at once. Player counts come from a Server
  /// List Ping against each server's `server-port`, which needs neither query
  /// nor rcon enabled. Uptime is derived from the tmux session start time.
  /// CPU and memory come from one batched `ps` over the tracked server pids;
  /// anything unavailable renders as `n/a` rather than a fabricated zero.
  Future<void> _runtimeStats(
    ConsumerProfile profile,
    String? inputInstance,
    _NativeIoBuffer io,
  ) async {
    final targets = <(ConsumerProfile, String)>[];
    if (inputInstance != null && inputInstance.trim().isNotEmpty) {
      final instance = inputInstance.trim();
      if (!_instanceExists(profile, instance)) {
        throw _NativeCommandException('Instance not found: $instance', 2);
      }
      targets.add((profile, instance));
    } else {
      final List<(ConsumerProfile, String)> candidates =
          <(ConsumerProfile, String)>[
            for (final ConsumerProfile candidate in ConsumerProfile.values)
              for (final String name in _instanceNames(candidate))
                (candidate, name),
          ];
      final List<bool> running =
          await boundedMap<(ConsumerProfile, String), bool>(
            candidates,
            ((ConsumerProfile, String) target) =>
                _runtimeRunning(target.$1, target.$2),
          );
      for (int index = 0; index < candidates.length; index++) {
        if (running[index]) {
          targets.add(candidates[index]);
        }
      }
    }

    if (targets.isEmpty) {
      io.write('[INFO] No running servers.');
      return;
    }

    final rows = await Future.wait(
      targets.map((target) async {
        final (consumer, instance) = target;
        final state = await _runtimeStateOf(consumer, instance);
        final port = _instanceGetServerPort(consumer, instance);
        final host = _instanceGetServerIp(consumer, instance);
        final uptime = await _runtimeUptime(consumer, instance);
        // Ping any server that is not stopped/stopping; the ping itself is the
        // ground truth for whether it is accepting players.
        final ping =
            (state != RuntimeState.stopped && state != RuntimeState.stopping)
            ? await pingMinecraftServer(host, port)
            : null;
        return (
          instance: instance,
          consumer: consumer.shortName,
          state: state,
          port: port,
          uptime: uptime,
          ping: ping,
          pid: _readPid(_runtimeServerPidFile(consumer, instance)),
        );
      }),
    );

    final psStats = await _sampleProcessStats(<int>[
      for (final row in rows)
        if (row.pid != null) row.pid!,
    ]);

    final useColor =
        io.stream &&
        stdout.hasTerminal &&
        !Platform.environment.containsKey('NO_COLOR');

    io.write('[OK] ${rows.length} server(s) running');
    io.write('');

    // Column indices are load-bearing: _statsColorCell paints STATE (2) and
    // PLAYERS (3), so new columns go after them.
    const columns = <TableColumn>[
      TableColumn(header: 'SERVER'),
      TableColumn(header: 'CONSUMER'),
      TableColumn(header: 'STATE'),
      TableColumn(header: 'PLAYERS'),
      TableColumn(header: 'CPU'),
      TableColumn(header: 'MEM'),
      TableColumn(header: 'UPTIME'),
      TableColumn(header: 'PORT'),
      TableColumn(header: 'VERSION'),
    ];
    final cells = rows
        .map((r) {
          final pid = r.pid;
          final stat = pid != null ? psStats[pid] : null;
          return <String>[
            r.instance,
            r.consumer,
            r.state.name,
            _statsPlayersCell(r.ping, r.state),
            formatCpuPercent(stat?.cpuPercent),
            formatBytes(stat?.rssBytes),
            r.uptime != null ? formatCompactDuration(r.uptime!) : 'n/a',
            '${r.port}',
            _statsVersionCell(r.ping),
          ];
        })
        .toList(growable: false);

    final lines = renderTable(
      columns: columns,
      rows: cells,
      bold: useColor,
      paintCell: useColor
          ? (int col, int row, String cell) =>
                _statsColorCell(col, cell, rows[row].state, rows[row].ping)
          : null,
    );
    for (final line in lines) {
      io.write(line);
    }

    final withPlayers = rows
        .where((r) => (r.ping?.sample.isNotEmpty ?? false))
        .toList(growable: false);
    if (withPlayers.isNotEmpty) {
      io.write('');
      io.write('Players online:');
      for (final r in withPlayers) {
        io.write('  ${r.instance}  ${r.ping!.sample.join(', ')}');
      }
    }
  }

  /// PLAYERS cell. Unavailable reads `n/a`, matching every other cell in
  /// this table; a running server that did not answer its ping keeps the
  /// distinct `?`, which says the count should have been there.
  String _statsPlayersCell(MinecraftPingResult? ping, RuntimeState state) {
    if (ping != null) {
      return '${ping.online}/${ping.max}';
    }
    return state == RuntimeState.running ? '?' : 'n/a';
  }

  /// VERSION cell: the version the ping reported, or `n/a` when there was no
  /// ping or the server named no version.
  String _statsVersionCell(MinecraftPingResult? ping) {
    final version = ping?.versionName ?? '';
    return version.isEmpty ? 'n/a' : version;
  }

  String _statsColorCell(
    int col,
    String padded,
    RuntimeState state,
    MinecraftPingResult? ping,
  ) {
    // STATE column.
    if (col == 2) {
      final code = switch (state) {
        RuntimeState.running => Ansi.green,
        RuntimeState.starting ||
        RuntimeState.stopping ||
        RuntimeState.restarting => Ansi.yellow,
        RuntimeState.stopped => Ansi.gray,
      };
      return '$code$padded${Ansi.reset}';
    }
    // PLAYERS column.
    if (col == 3) {
      if (ping == null) {
        return '${Ansi.gray}$padded${Ansi.reset}';
      }
      if (ping.online > 0) {
        return '${Ansi.green}$padded${Ansi.reset}';
      }
    }
    return padded;
  }

  /// Best-effort uptime for a running instance: the tmux session start time,
  /// or on Windows the server PID file mtime. Null when unknown.
  Future<Duration?> _runtimeUptime(
    ConsumerProfile profile,
    String instance,
  ) async {
    if (!Platform.isWindows) {
      final DateTime? created = (await _tmuxSessions())
          .sessions[_tmuxSessionName(profile, instance)]
          ?.created;
      if (created == null) return null;
      final Duration delta = DateTime.now().difference(created);
      return delta.isNegative ? null : delta;
    }

    // A concurrent `runtime stop` deletes the pid file, so it can vanish
    // before the mtime read. Losing that race degrades to "unknown".
    try {
      final Duration delta = DateTime.now().difference(
        File(_runtimeServerPidFile(profile, instance)).lastModifiedSync(),
      );
      return delta.isNegative ? null : delta;
    } on FileSystemException {
      return null;
    }
  }

  Future<List<String>> _runtimeListRunning(ConsumerProfile profile) async {
    final List<String> names = _instanceNames(profile);
    final List<bool> running = await boundedMap<String, bool>(
      names,
      (String name) => _runtimeRunning(profile, name),
    );
    return <String>[
      for (int index = 0; index < names.length; index++)
        if (running[index]) names[index],
    ];
  }

  /// On macOS/Linux a live tmux pane means a running server. Without one,
  /// a pid file naming this instance's live JVM still does (a session on a
  /// tmux server we cannot see); any other pid file is stale and removed.
  /// When tmux cannot be read at all, [fresh] callers, which act on the
  /// answer, get an error instead of a guess.
  Future<bool> _runtimeRunning(
    ConsumerProfile profile,
    String instance, {
    bool fresh = false,
  }) async {
    if (Platform.isWindows) {
      final int? serverPid = _readPid(_runtimeServerPidFile(profile, instance));
      return serverPid != null &&
          await _runtimeWindowsHostOwned(profile, instance) &&
          await _pidRunning(serverPid);
    }
    final String name = _tmuxSessionName(profile, instance);
    _TmuxSnapshot snapshot = await _tmuxSessions(fresh: fresh);
    _TmuxSession? session = snapshot.sessions[name];
    if (session != null && !session.live) {
      // remain-on-exit kept a dead pane. Re-check before killing: a cached
      // snapshot can predate a fresh launch under the same name.
      snapshot = await _tmuxSessions(fresh: true);
      session = snapshot.sessions[name];
      if (session != null && !session.live) {
        await _tmuxKillSession(name);
        session = null;
      }
    }
    if (session != null) return true;
    if (await _runtimeVerifiedPid(profile, instance) != null) return true;
    final String? error = snapshot.error;
    if (error != null) {
      if (!fresh) return false;
      throw _NativeCommandException(
        'Cannot tell whether $instance is running: tmux list-panes failed '
        '($error). Nothing was changed.',
        1,
      );
    }
    _runtimeForgetStalePid(profile, instance, before: snapshot.takenAt);
    return false;
  }

  /// Filesystems with 1-2 s timestamps can date a pid file written just
  /// after a snapshot to before it.
  static const Duration _pidFileClockSlack = Duration(seconds: 3);

  /// Deletes the server pid file unless it was written after [before], when
  /// a launch may have started after the snapshot that found no session.
  void _runtimeForgetStalePid(
    ConsumerProfile profile,
    String instance, {
    required DateTime before,
  }) {
    final File file = File(_runtimeServerPidFile(profile, instance));
    try {
      if (file.lastModifiedSync().isBefore(
        before.subtract(_pidFileClockSlack),
      )) {
        file.deleteSync();
      }
    } on FileSystemException {
      // Already gone.
    }
  }

  /// Cancels a pending in-game /restart. The stamp outlives the marker, so
  /// a marker the dying JVM's waiter writes after this stop still reads as
  /// cancelled; the next user start clears it.
  void _runtimeCancelRestart(ConsumerProfile profile, String instance) {
    File(_runtimeRestartPendingFile(profile, instance)).deleteSyncSafe();
    File(_runtimeRestartCancelledFile(profile, instance))
      ..createSync(recursive: true)
      ..writeAsStringSync('${DateTime.now().toIso8601String()}\n');
  }

  bool _runtimeRestartCancelled(ConsumerProfile profile, String instance) =>
      !File(_runtimeRestartPendingFile(profile, instance)).existsSync() ||
      File(_runtimeRestartCancelledFile(profile, instance)).existsSync();

  bool _runtimeRestartPending(ConsumerProfile profile, String instance) {
    final file = File(_runtimeRestartPendingFile(profile, instance));
    if (File(_runtimeRestartCancelledFile(profile, instance)).existsSync()) {
      file.deleteSyncSafe();
      return false;
    }
    final DateTime modified;
    try {
      // A concurrent stop may delete the marker at any moment.
      modified = file.lastModifiedSync();
    } on FileSystemException {
      return false;
    }
    final fresh = runtimeRestartMarkerFresh(modified, DateTime.now());
    if (!fresh) {
      file.deleteSyncSafe();
    }
    return fresh;
  }

  Future<RuntimeState> _runtimeStateOf(
    ConsumerProfile profile,
    String instance,
  ) async {
    final bool restartPending = _runtimeRestartPending(profile, instance);
    if (!await _runtimeRunning(profile, instance)) {
      return restartPending ? RuntimeState.restarting : RuntimeState.stopped;
    }
    final RuntimeState fromLog = readRuntimeLogState(
      File(_runtimeLogFile(profile, instance)),
      File(p.join(_instanceDir(profile, instance), 'logs', 'latest.log')),
    );
    if (fromLog == RuntimeState.running) {
      // Restart completed; any leftover marker is stale.
      File(_runtimeRestartPendingFile(profile, instance)).deleteSyncSafe();
      return RuntimeState.running;
    }
    return restartPending ? RuntimeState.restarting : fromLog;
  }

  Future<bool> _tmuxInstalled() async {
    final result = await _runProcess('tmux', <String>['-V']);
    return result.exitCode == 0;
  }

  /// Maps every character outside `[A-Za-z0-9_-]` to `-`. Not one-to-one
  /// ("a.b" and "a-b" share a session), so [_ensureSessionNameFree] refuses
  /// to create a clashing instance; changing the mapping instead would orphan
  /// running sessions and the `mc-<consumer>-<name>` targets people script.
  String _tmuxNamePart(String value) =>
      value.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '-');

  void _ensureSessionNameFree(ConsumerProfile profile, String name) {
    // Windows hosts runtimes without tmux sessions.
    if (Platform.isWindows) return;
    final String session = _tmuxSessionName(profile, name);
    for (final String other in _instanceNames(profile)) {
      if (other != name && _tmuxSessionName(profile, other) == session) {
        throw _NativeCommandException(
          'Instance $name would share tmux session $session with $other; '
          'pick another name',
          2,
        );
      }
    }
  }

  String _tmuxSessionName(ConsumerProfile profile, String instance) =>
      'mc-${_tmuxNamePart(profile.shortName)}-${_tmuxNamePart(instance)}';

  /// The `+` keeps this name out of reach of any instance session name.
  String _allConsolesSessionName(ConsumerProfile profile) =>
      'mc-${_tmuxNamePart(profile.shortName)}+consoles';

  String _pluginsWatchSessionName(
    ConsumerProfile profile, {
    required bool mods,
  }) =>
      'watch-${_tmuxNamePart(profile.shortName)}-${mods ? 'mods' : 'plugins'}';

  /// Exact target for a session's current window and active pane. A bare
  /// name prefix-matches ("test" finds "test2"), and literal `:0` / `:0.0`
  /// indexes miss under base-index or pane-base-index 1.
  String _tmuxTarget(String session) => '=$session:';

  /// Every tmux session from one `list-panes -a`, shared by all state queries
  /// for [_tmuxSnapshotTtl] so a dashboard sweep costs one tmux call. Pass
  /// [fresh] where a command acts on the answer. No server means no sessions.
  Future<_TmuxSnapshot> _tmuxSessions({bool fresh = false}) {
    final DateTime now = DateTime.now();
    final Future<_TmuxSnapshot>? cached = _tmuxSnapshot;
    if (!fresh &&
        cached != null &&
        now.difference(_tmuxSnapshotAt) < _tmuxSnapshotTtl) {
      return cached;
    }
    _tmuxSnapshotAt = now;
    return _tmuxSnapshot = _tmuxListSessions(now);
  }

  Future<_TmuxSnapshot> _tmuxListSessions(DateTime takenAt) async {
    final ProcessResult result = await _runProcess('tmux', <String>[
      'list-panes',
      '-a',
      '-F',
      '#{session_name}\t#{pane_dead}\t#{session_created}',
    ]);
    final Map<String, _TmuxSession> sessions = <String, _TmuxSession>{};
    final String stderr = result.stderr.toString().trim();
    // No server (or no socket yet) and no tmux at all both mean no sessions.
    final bool known =
        result.exitCode == 0 ||
        result.exitCode == 127 ||
        stderr.contains('no server running') ||
        stderr.contains('error connecting to');
    if (result.exitCode == 0) {
      for (final String line in (result.stdout ?? '').toString().split('\n')) {
        final List<String> fields = line.split('\t');
        if (fields.length < 3 || fields.first.isEmpty) continue;
        final int? created = int.tryParse(fields[2].trim());
        sessions[fields.first] = (
          live:
              (sessions[fields.first]?.live ?? false) ||
              fields[1].trim() == '0',
          created: created == null || created <= 0
              ? null
              : DateTime.fromMillisecondsSinceEpoch(created * 1000),
        );
      }
    }
    return _TmuxSnapshot(
      takenAt,
      sessions,
      error: known
          ? null
          : (stderr.isEmpty ? 'exit ${result.exitCode}' : stderr),
    );
  }

  void _tmuxInvalidate() => _tmuxSnapshot = null;

  Future<bool> _tmuxSessionExists(String name) async =>
      (await _tmuxSessions(fresh: true)).sessions.containsKey(name);

  Future<bool> _tmuxKillSession(String name) async {
    final ProcessResult result = await _runProcess('tmux', <String>[
      'kill-session',
      '-t',
      _tmuxTarget(name),
    ]);
    _tmuxInvalidate();
    return result.exitCode == 0;
  }

  Future<bool> _pidRunning(int pid) async {
    try {
      if (Platform.isWindows) {
        final ProcessResult result = await Process.run('tasklist.exe', <String>[
          '/FI',
          'PID eq $pid',
          '/FO',
          'CSV',
          '/NH',
        ], runInShell: false);
        if (result.exitCode != 0) {
          return false;
        }
        return RegExp(
          '^"[^"]+","$pid",',
          multiLine: true,
        ).hasMatch(result.stdout.toString());
      }
      final result = await Process.run('kill', <String>['-0', '$pid']);
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _runtimeWindowsHostOwned(
    ConsumerProfile profile,
    String instance,
  ) async {
    if (!Platform.isWindows) {
      return false;
    }
    final int? hostPid = _readPid(_runtimeHostPidFile(profile, instance));
    final File tokenFile = File(_runtimeHostTokenFile(profile, instance));
    if (hostPid == null || !tokenFile.existsSync()) {
      return false;
    }
    final String token = tokenFile.readAsStringSync().trim();
    if (!RegExp(r'^[0-9a-f]{32,128}$').hasMatch(token)) {
      return false;
    }
    return _windowsOwnerHeartbeatValid(
      hostPid,
      token,
      File(_runtimeHostOwnerFile(profile, instance)),
    );
  }

  Future<bool> _windowsWatcherOwned(ConsumerProfile profile, bool mods) async {
    if (!Platform.isWindows) {
      return false;
    }
    final int? watcherPid = _readPid(_pluginsWatchPidFile(profile, mods: mods));
    final File tokenFile = File(_pluginsWatchTokenFile(profile, mods: mods));
    if (watcherPid == null || !tokenFile.existsSync()) {
      return false;
    }
    final String token = tokenFile.readAsStringSync().trim();
    if (!RegExp(r'^[0-9a-f]{32,128}$').hasMatch(token)) {
      return false;
    }
    return _windowsOwnerHeartbeatValid(
      watcherPid,
      token,
      File(_pluginsWatchOwnerFile(profile, mods: mods)),
    );
  }

  Future<bool> _windowsOwnerHeartbeatValid(
    int pid,
    String token,
    File ownerFile,
  ) async {
    try {
      if (!ownerFile.existsSync()) {
        return false;
      }
      final List<String> lines = ownerFile.readAsLinesSync();
      if (lines.length != 3 ||
          int.tryParse(lines[0].trim()) != pid ||
          lines[1].trim() != token) {
        return false;
      }
      final DateTime? writtenAt = DateTime.tryParse(lines[2].trim());
      if (writtenAt == null ||
          DateTime.now().difference(writtenAt).abs() >
              const Duration(seconds: 5)) {
        return false;
      }
      return await _pidRunning(pid);
    } on FileSystemException {
      return false;
    }
  }

  void _writeWindowsOwnerHeartbeat(File ownerFile, String token) {
    ownerFile.createSync(recursive: true);
    ownerFile.writeAsStringSync(
      '$pid\n$token\n${DateTime.now().toIso8601String()}\n',
      flush: true,
    );
  }

  Future<bool> _killWindowsProcessTree(int pid) async {
    try {
      final ProcessResult result = await Process.run('taskkill.exe', <String>[
        '/PID',
        '$pid',
        '/T',
        '/F',
      ], runInShell: false);
      if (result.exitCode != 0) {
        return false;
      }
    } on ProcessException {
      try {
        if (!Process.killPid(pid, ProcessSignal.sigkill)) {
          return false;
        }
      } catch (_) {}
    }
    for (var attempt = 0; attempt < 20; attempt++) {
      if (!await _pidRunning(pid)) {
        return true;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return !await _pidRunning(pid);
  }

  String _runtimeSettingsFile(ConsumerProfile profile, {String? instance}) {
    return instance == null
        ? p.join(_stateDir(profile), 'runtime-settings.env')
        : p.join(_instanceDir(profile, instance), '.multiplexor-runtime.env');
  }

  Map<String, String> _runtimeSettingsValues(File file) {
    final Map<String, String> values = <String, String>{};
    if (!file.existsSync()) return values;
    for (final String raw in file.readAsLinesSync()) {
      final String line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final int separator = line.indexOf('=');
      if (separator <= 0) {
        throw _NativeCommandException(
          'Invalid runtime setting in ${file.path}: $line',
          2,
        );
      }
      values[line.substring(0, separator).trim()] = line
          .substring(separator + 1)
          .trim();
    }
    return values;
  }

  _RuntimeSettingsData _runtimeSettingsLoad(
    ConsumerProfile profile, {
    String? instance,
    bool includeEnvironment = true,
  }) {
    final Map<String, String> values = <String, String>{};
    void overlay(Map<String, String> layer) {
      values.addAll(layer);
      final String? preset = layer['JVM_PROFILE']?.toLowerCase();
      if (preset != null && !layer.containsKey('JVM_ARGS')) {
        final String? presetArgs = _runtimeSettingsPresets[preset];
        if (presetArgs == null) {
          throw _NativeCommandException('Unknown JVM preset: $preset', 2);
        }
        values['JVM_ARGS'] = presetArgs;
      }
    }

    overlay(_runtimeSettingsValues(File(_runtimeSettingsFile(profile))));
    if (instance != null && _instanceIsVelocity(profile, instance)) {
      overlay(const <String, String>{
        'HEAP_SIZE': '1G',
        'JVM_PROFILE': 'vanilla',
        'CONSOLE_LOG_FORMAT': 'default',
      });
    }
    if (instance != null) {
      overlay(
        _runtimeSettingsValues(
          File(_runtimeSettingsFile(profile, instance: instance)),
        ),
      );
    }
    if (includeEnvironment) {
      final Map<String, String> environment = <String, String>{};
      for (final String key in const <String>[
        'HEAP_SIZE',
        'JVM_PROFILE',
        'JVM_ARGS',
        'JAVA_EXECUTABLE',
      ]) {
        final String? value = Platform.environment[key]?.trim();
        if (value != null && value.isNotEmpty) environment[key] = value;
      }
      overlay(environment);
    }
    const _RuntimeSettingsData defaults = _RuntimeSettingsData.defaults;
    final String heap = (values['HEAP_SIZE'] ?? defaults.heap).toUpperCase();
    if (!_runtimeHeapLooksValid(heap)) {
      throw _NativeCommandException('Invalid runtime heap: $heap', 2);
    }
    final String javaExecutable =
        values['JAVA_EXECUTABLE'] ?? defaults.javaExecutable;
    if (javaExecutable.isEmpty) {
      throw _NativeCommandException('Java executable cannot be empty', 2);
    }
    final String runtimeProfile = (values['JVM_PROFILE'] ?? defaults.profile)
        .toLowerCase();
    final String jvmArgs =
        values['JVM_ARGS'] ??
        _runtimeSettingsPresets[runtimeProfile] ??
        defaults.jvmArgs;
    final String logFormat =
        values['CONSOLE_LOG_FORMAT'] ?? defaults.consoleLogFormat;
    if (logFormat != 'minimal' && logFormat != 'default') {
      throw _NativeCommandException(
        'Invalid console log format: $logFormat',
        2,
      );
    }
    return _RuntimeSettingsData(
      heap: heap,
      javaExecutable: javaExecutable,
      jvmArgs: jvmArgs,
      profile: _runtimeSettingsGuessProfileForArgs(jvmArgs),
      noLineWrap: _parseBoolSetting(
        values['NO_LINE_WRAP'] ?? '',
        defaultValue: defaults.noLineWrap,
      ),
      consoleLogFormat: logFormat,
    );
  }

  void _runtimeSettingsSave(
    ConsumerProfile profile,
    _RuntimeSettingsData settings, {
    String? instance,
    Set<String>? keys,
  }) {
    final File file = File(_runtimeSettingsFile(profile, instance: instance));
    final Map<String, String> updated = <String, String>{
      'HEAP_SIZE': settings.heap,
      'JAVA_EXECUTABLE': settings.javaExecutable,
      'JVM_PROFILE': settings.profile,
      'JVM_ARGS': settings.jvmArgs,
      'NO_LINE_WRAP': '${settings.noLineWrap}',
      'CONSOLE_LOG_FORMAT': settings.consoleLogFormat,
    };
    final Map<String, String> values = _runtimeSettingsValues(file);
    for (final MapEntry<String, String> entry in updated.entries) {
      if (keys == null || keys.contains(entry.key)) {
        values[entry.key] = entry.value;
      }
    }
    file.createSync(recursive: true);
    file.writeAsStringSync(
      '${values.entries.map((MapEntry<String, String> entry) => '${entry.key}=${entry.value}').join('\n')}\n',
    );
  }

  Future<String> _runtimeJavaPreflight(
    ConsumerProfile profile,
    String? instance, {
    String? minecraft,
  }) async {
    final _RuntimeSettingsData settings = _runtimeSettingsLoad(
      profile,
      instance: instance,
    );
    final String executable = settings.javaExecutable;
    final int major = await _javaInspector(executable);
    if (instance != null && _instanceIsVelocity(profile, instance)) {
      final String version =
          _serverSource(profile, instance)['velocity_version'] ?? '';
      final int required = version.startsWith('3.') ? 21 : 25;
      if (major < required) {
        throw _NativeCommandException(
          'Velocity ${version.isEmpty ? '(unversioned jar)' : version} requires Java $required or newer; '
          '"$executable" is Java $major. Use runtime settings set-java <executable> --instance $instance.',
          2,
        );
      }
      return executable;
    }
    final String? version =
        minecraft ??
        (instance == null ? null : _serverSource(profile, instance)['mc']);
    final int? required = minimumMinecraftJava(version);
    if (required != null && major < required) {
      throw _NativeCommandException(
        'Minecraft $version requires Java $required or newer; "$executable" is Java $major. '
        'Use runtime settings set-java <executable>${instance == null ? '' : ' --instance $instance'}.',
        2,
      );
    }
    return executable;
  }

  bool _parseBoolSetting(String value, {required bool defaultValue}) {
    final normalized = value.trim().toLowerCase();
    if (normalized == 'true' ||
        normalized == 'on' ||
        normalized == '1' ||
        normalized == 'yes') {
      return true;
    }
    if (normalized == 'false' ||
        normalized == 'off' ||
        normalized == '0' ||
        normalized == 'no') {
      return false;
    }
    return defaultValue;
  }

  bool _runtimeHeapLooksValid(String heap) {
    return RegExp(r'^[1-9][0-9]*[GgMm]$').hasMatch(heap.trim());
  }

  String _runtimeSettingsGuessProfileForArgs(String args) {
    final normalized = args.trim().replaceAll(RegExp(r'\s+'), ' ');
    for (final entry in _runtimeSettingsPresets.entries) {
      final candidate = entry.value.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (candidate == normalized) {
        return entry.key;
      }
    }
    return 'custom';
  }

  /// Writes (if missing) a per-instance log4j2 config that strips the
  /// `[time level]: ` prefix from the console while keeping a full file
  /// appender targeting `logs/latest.log` — so `cat logs/latest.log` still
  /// shows timestamps and levels. Returns the absolute path to the config.
  ///
  /// The Root logger also carries a [RegexFilter] that drops the RCON client
  /// connect/disconnect lines (`Thread RCON Client /… started` /
  /// `… shutting down`). Those are pure noise from the manager's own live TPS
  /// polling, not the operator's traffic. The filter matches message text
  /// rather than a logger name so it works across server versions and mapping
  /// schemes, and it targets only `RCON Client` thread lifecycle lines so real
  /// RCON warnings and errors still surface. It applies to both the console and
  /// `logs/latest.log`, so the spam is gone from the file too.
  String _ensureMinimalLog4jConfig(
    ConsumerProfile profile,
    String instance,
    _LaunchTarget launch,
  ) {
    final dir = _instanceDir(profile, instance);
    final path = p.join(dir, '.multiplexor-log4j2.xml');
    final String body = buildMinimalLog4jConfig(
      _instanceSourceType(profile, instance),
      jarPath: launch.kind == _LaunchKind.jar ? launch.path : null,
    );
    final file = File(path);
    if (!file.existsSync() || file.readAsStringSync() != body) {
      file
        ..createSync(recursive: true)
        ..writeAsStringSync(body);
    }
    return path;
  }

  List<String> _javaArgsForLaunch(
    _LaunchTarget launch,
    _RuntimeSettingsData settings, {
    String? workingDirectory,
    String? log4jConfigPath,
    bool proxy = false,
  }) {
    final heap = settings.heap;
    final jvmArgsRaw = settings.jvmArgs;

    final flags = jvmArgsRaw
        .split(RegExp(r'\s+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);

    final List<String> extraJvm = <String>[
      if (log4jConfigPath != null && log4jConfigPath.isNotEmpty)
        '-Dlog4j.configurationFile=$log4jConfigPath',
      // Windows would write the console in its own code page.
      if (Platform.isWindows)
        for (final String stream in <String>['stdin', 'stdout', 'stderr'])
          '-D$stream.encoding=UTF-8',
    ];

    if (launch.kind == _LaunchKind.argsFile) {
      var argsFile = launch.path;
      if (workingDirectory != null && workingDirectory.isNotEmpty) {
        if (p.isAbsolute(argsFile)) {
          // Prefer real-path comparison so symlink working dirs can use
          // relative @args paths (important for bracketed workspace paths).
          final realWorkingDirectory = _tryResolveRealPath(workingDirectory);
          final realArgsFile = _tryResolveRealPath(argsFile);
          if (realWorkingDirectory != null && realArgsFile != null) {
            try {
              final relative = p.relative(
                realArgsFile,
                from: realWorkingDirectory,
              );
              if (!relative.startsWith('..')) {
                argsFile = relative;
              }
            } catch (_) {}
          }
        }

        if (p.isAbsolute(argsFile)) {
          try {
            final relative = p.relative(argsFile, from: workingDirectory);
            if (!relative.startsWith('..')) {
              argsFile = relative;
            }
          } catch (_) {}
        }
      }

      return <String>[
        '-Xms$heap',
        '-Xmx$heap',
        // Enables the Vector API for servers that use SIMD optimizations
        // (e.g. Pufferfish-derived forks); ignored when nothing uses it.
        '--add-modules=jdk.incubator.vector',
        ...extraJvm,
        ...flags,
        '@$argsFile',
        'nogui',
      ];
    }

    return <String>[
      '-Xms$heap',
      '-Xmx$heap',
      if (!proxy) '--add-modules=jdk.incubator.vector',
      ...extraJvm,
      ...flags,
      '-jar',
      launch.path,
      if (!proxy) '--nogui',
    ];
  }

  String _runtimeLaunchWorkingDir(ConsumerProfile profile, String instance) {
    final instanceDir = _instanceDir(profile, instance);
    if (Platform.isWindows ||
        (!instanceDir.contains('[') && !instanceDir.contains(']'))) {
      return instanceDir;
    }

    final linksRoot = p.join(
      Directory.systemTemp.path,
      'multiplexor-path-links',
      '${profile.shortName}-${_stablePathHash(context.rootDir)}',
    );
    Directory(linksRoot).createSync(recursive: true);
    final linkPath = p.join(linksRoot, instance);
    _replaceWithSymlink(linkPath, instanceDir);
    return linkPath;
  }

  String? _tryResolveRealPath(String path) {
    try {
      return Directory(path).resolveSymbolicLinksSync();
    } catch (_) {}

    try {
      return File(path).resolveSymbolicLinksSync();
    } catch (_) {}

    return null;
  }

  String _stablePathHash(String input) {
    const int offset = 0x811C9DC5;
    const int prime = 0x01000193;
    var hash = offset;
    for (final codeUnit in input.codeUnits) {
      hash ^= codeUnit;
      hash = (hash * prime) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }

  bool _shouldUseExternalInstanceStore(ConsumerProfile profile) {
    if (_isPluginConsumer(profile)) {
      return false;
    }
    return context.rootDir.contains('[') || context.rootDir.contains(']');
  }

  String _externalInstanceStoreRoot() {
    final String? home = Platform.isWindows
        ? Platform.environment['USERPROFILE'] ??
              Platform.environment['LOCALAPPDATA'] ??
              Platform.environment['HOME']
        : Platform.environment['HOME'];
    if (home != null && home.trim().isNotEmpty) {
      return p.join(home, '.multiplexor');
    }
    return p.join(Directory.systemTemp.path, 'multiplexor');
  }

  void _migrateLegacyInstancesDirectory(String legacyDir, String externalDir) {
    final legacyType = FileSystemEntity.typeSync(legacyDir, followLinks: false);
    if (legacyType != FileSystemEntityType.directory) {
      return;
    }

    final legacyEntries = Directory(
      legacyDir,
    ).listSync(recursive: false, followLinks: false);
    for (final entry in legacyEntries) {
      final base = p.basename(entry.path);
      final destination = p.join(externalDir, base);
      final destinationType = FileSystemEntity.typeSync(
        destination,
        followLinks: false,
      );
      if (destinationType != FileSystemEntityType.notFound) {
        continue;
      }

      try {
        entry.renameSync(destination);
        continue;
      } catch (_) {}

      if (entry is Directory) {
        _copyDirectory(entry, Directory(destination));
        Directory(entry.path).deleteSync(recursive: true);
      } else if (entry is File) {
        File(destination).createSync(recursive: true);
        entry.copySync(destination);
        entry.deleteSync();
      } else if (entry is Link) {
        _replaceWithSymlink(destination, entry.targetSync());
        entry.deleteSync();
      }
    }
  }

  _LaunchTarget _runtimeLaunchTarget(ConsumerProfile profile, String instance) {
    final source = _serverSource(profile, instance);
    final launch = source['launch'] ?? '';

    if (launch == 'argsfile') {
      final rel = source['args_file_rel'] ?? '';
      if (rel.isEmpty) {
        return _LaunchTarget(kind: _LaunchKind.argsFile, path: '');
      }
      return _LaunchTarget(
        kind: _LaunchKind.argsFile,
        path: p.join(_instanceDir(profile, instance), rel),
      );
    }

    if (launch == 'jar') {
      final rel = source['jar_rel'] ?? '';
      if (rel.isNotEmpty) {
        return _LaunchTarget(
          kind: _LaunchKind.jar,
          path: p.join(_instanceDir(profile, instance), rel),
        );
      }

      final abs = source['jar'] ?? '';
      if (abs.isNotEmpty) {
        return _LaunchTarget(kind: _LaunchKind.jar, path: abs);
      }
    }

    return _LaunchTarget(
      kind: _LaunchKind.jar,
      path: p.join(_instanceDir(profile, instance), 'server.jar'),
    );
  }

  Future<void> _runtimePrepareInstancePort(
    ConsumerProfile profile,
    String instance,
    _NativeIoBuffer io,
  ) async {
    final int current = _instanceGetServerPort(profile, instance);
    if (!_reservedRuntimePorts.contains(current) &&
        !await _runtimePortInUse(profile, instance, current)) {
      return;
    }
    if ((_serverSource(profile, instance)['network'] ?? '').isNotEmpty ||
        _instanceIsVelocity(profile, instance)) {
      throw _NativeCommandException(
        'Port $current is already in use for $instance. Network ports are fixed; stop the conflicting process or change the network configuration.',
        2,
      );
    }
    int port = 25565;
    while (port <= 65535) {
      if (!_reservedRuntimePorts.contains(port) &&
          !await _runtimePortInUse(profile, instance, port)) {
        if (current != port) {
          _instanceSetServerPort(profile, instance, port);
          io.write('[INFO] Auto-assigned port for $instance: $port');
        }
        return;
      }
      port++;
    }

    throw _NativeCommandException('No available port found in 25565-65535', 2);
  }

  Future<bool> _runtimePortInUse(
    ConsumerProfile profile,
    String instance,
    int port,
  ) async {
    for (final NetworkDefinition network in _networkStore.list()) {
      if (network.port == port &&
          (profile != ConsumerProfile.plugin || network.proxy != instance)) {
        return true;
      }
      for (final NetworkMember member in network.members) {
        if (member.port == port &&
            (member.consumer != profile || member.instance != instance)) {
          return true;
        }
      }
    }
    for (final candidateProfile in ConsumerProfile.values) {
      for (final other in _instanceNames(candidateProfile)) {
        if (candidateProfile == profile && other == instance) {
          continue;
        }
        final int? otherRcon = int.tryParse(
          _instanceGetProperty(candidateProfile, other, 'rcon.port') ?? '',
        );
        if ((_instanceGetServerPort(candidateProfile, other) == port ||
                otherRcon == port) &&
            await _runtimeRunning(candidateProfile, other)) {
          return true;
        }
      }
    }

    if (await _runtimeSocketPortInUse(port)) {
      return true;
    }

    return false;
  }

  Future<int?> _runtimePrepareRconPort(
    ConsumerProfile profile,
    String instance,
    _NativeIoBuffer io,
  ) async {
    if (_instanceGetProperty(profile, instance, 'enable-rcon') != 'true') {
      return null;
    }
    final int serverPort = _instanceGetServerPort(profile, instance);
    final int configured =
        int.tryParse(
          _instanceGetProperty(profile, instance, 'rcon.port') ?? '',
        ) ??
        (serverPort + 10000 <= 65535 ? serverPort + 10000 : serverPort - 10000);

    Future<bool> available(int candidate) async {
      if (candidate < 1 ||
          candidate > 65535 ||
          candidate == serverPort ||
          _reservedRuntimePorts.contains(candidate)) {
        return false;
      }
      for (final ConsumerProfile candidateProfile in ConsumerProfile.values) {
        for (final String other in _instanceNames(candidateProfile)) {
          if (candidateProfile == profile && other == instance) {
            continue;
          }
          if (_instanceGetServerPort(candidateProfile, other) == candidate) {
            return false;
          }
          final int? otherRcon = int.tryParse(
            _instanceGetProperty(candidateProfile, other, 'rcon.port') ?? '',
          );
          if (otherRcon == candidate) {
            return false;
          }
        }
      }
      return !await _runtimeSocketPortInUse(candidate);
    }

    int candidate = configured.clamp(1, 65535);
    for (var attempt = 0; attempt < 65535; attempt++) {
      if (await available(candidate)) {
        if (_instanceGetProperty(profile, instance, 'rcon.port') !=
            '$candidate') {
          _instanceSetProperties(profile, instance, <String, String>{
            'rcon.port': '$candidate',
          });
          io.write('[INFO] Auto-assigned RCON port for $instance: $candidate');
        }
        return candidate;
      }
      candidate = candidate == 65535 ? 1024 : candidate + 1;
    }
    throw _NativeCommandException('No available RCON port found', 2);
  }

  Future<bool> _runtimeSocketPortInUse(int port) async {
    if (_portInUse != null) {
      return _portInUse(port);
    }
    if (!await _runtimeCanBind(InternetAddress.anyIPv4, port)) {
      return true;
    }
    if (!await _runtimeCanBind(InternetAddress.loopbackIPv4, port)) {
      return true;
    }
    if (!await _runtimeCanBind(InternetAddress.anyIPv6, port, v6Only: true)) {
      return true;
    }
    if (!await _runtimeCanBind(
      InternetAddress.loopbackIPv6,
      port,
      v6Only: true,
    )) {
      return true;
    }
    return false;
  }

  Future<int?> _awaitRuntimeServerPid(
    ConsumerProfile profile,
    String instance,
  ) async {
    for (var attempt = 0; attempt < 10; attempt++) {
      final pid = _readPid(_runtimeServerPidFile(profile, instance));
      if (pid != null && await _pidRunning(pid)) {
        return pid;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return null;
  }

  Future<bool> _runtimeCanBind(
    InternetAddress address,
    int port, {
    bool v6Only = false,
  }) async {
    try {
      final ServerSocket socket = await ServerSocket.bind(
        address,
        port,
        v6Only: v6Only,
      );
      await socket.close();
      return true;
    } on SocketException catch (error) {
      return address.type == InternetAddressType.IPv6 &&
          const <int>{
            47,
            49,
            97,
            99,
            10047,
            10049,
          }.contains(error.osError?.errorCode);
    }
  }

  void _configStatus(
    ConsumerProfile profile,
    String instance,
    _NativeIoBuffer io,
  ) {
    if (!_instanceExists(profile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }

    for (final rel in _sharedConfigFilesForInstance(profile, instance)) {
      final src = p.join(_instanceDir(profile, instance), rel);
      if (_isLink(src)) {
        io.write('FILE $rel -> symlink (${Link(src).targetSync()})');
      } else {
        io.write('FILE $rel -> local');
      }
    }

    for (final rel in _sharedConfigDirsBase) {
      final src = p.join(_instanceDir(profile, instance), rel);
      if (_isLink(src)) {
        io.write('DIR  $rel -> symlink (${Link(src).targetSync()})');
      } else {
        io.write('DIR  $rel -> local');
      }
    }
  }

  void _configLinkInstance(ConsumerProfile profile, String instance) {
    if (_instanceIsVelocity(profile, instance)) return;
    if (!_instanceExists(profile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }

    final instanceDir = _instanceDir(profile, instance);

    for (final rel in _sharedConfigFilesForInstance(profile, instance)) {
      final src = p.join(instanceDir, rel);
      if (!_isLink(src)) {
        continue;
      }
      final target = _resolveLinkTargetAbsolute(src);
      Link(src).deleteSync();
      Directory(p.dirname(src)).createSync(recursive: true);
      if (target != null && File(target).existsSync()) {
        File(target).copySync(src);
      } else {
        File(src).createSync(recursive: true);
      }
    }

    for (final rel in _sharedConfigDirsBase) {
      final src = p.join(instanceDir, rel);
      if (!_isLink(src)) {
        continue;
      }
      final target = _resolveLinkTargetAbsolute(src);
      Link(src).deleteSync();
      if (target != null && Directory(target).existsSync()) {
        _copyDirectory(Directory(target), Directory(src));
      } else {
        Directory(src).createSync(recursive: true);
      }
    }
  }

  void _irisPacksLinkInstance(ConsumerProfile profile, String instance) {
    if (_instanceIsVelocity(profile, instance)) return;
    if (!_isPluginConsumer(profile)) {
      return;
    }
    if (!_instanceExists(profile, instance)) {
      return;
    }

    final shared = _irisSharedPacksDir(profile);
    final src = p.join(
      _instanceDir(profile, instance),
      'plugins',
      'iris',
      'packs',
    );
    Directory(shared).createSync(recursive: true);
    Directory(p.dirname(src)).createSync(recursive: true);

    if (_isLink(src)) {
      final current = Link(src).targetSync();
      final absolute = p.isAbsolute(current)
          ? current
          : p.normalize(p.join(p.dirname(src), current));
      if (absolute == shared) {
        return;
      }
      Link(src).deleteSync();
    }

    if (Directory(src).existsSync()) {
      _copyDirectory(Directory(src), Directory(shared));
      Directory(src).deleteSync(recursive: true);
    } else if (File(src).existsSync()) {
      File(src).deleteSync();
    }

    _replaceWithSymlink(src, shared);
  }

  _DropinSyncReport _pluginsSyncInstance(
    ConsumerProfile profile,
    String instance, {
    required bool clean,
    required bool sourceModsOverride,
    required bool strict,
    required bool preserveLocalChanges,
  }) {
    final String sourceKind = sourceModsOverride || !_isPluginConsumer(profile)
        ? 'mods'
        : 'plugins';
    return _syncDropinSourceToInstance(
      targetProfile: profile,
      instance: instance,
      sourceProfile: profile,
      sourceKind: sourceKind,
      clean: clean,
      strict: strict,
      preserveLocalChanges: preserveLocalChanges,
    );
  }

  _DropinSyncReport _syncDropinSourceToInstance({
    required ConsumerProfile targetProfile,
    required String instance,
    required ConsumerProfile sourceProfile,
    required String sourceKind,
    required bool clean,
    required bool strict,
    required bool preserveLocalChanges,
  }) {
    if (!_instanceExists(targetProfile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }

    if (!_instanceSubscribesToDropinSource(
      targetProfile,
      instance,
      sourceProfile: sourceProfile,
      sourceKind: sourceKind,
    )) {
      return const _DropinSyncReport(
        copiedJars: <String>[],
        preservedJars: <String>[],
        failedJars: <String>[],
      );
    }

    final String source = sourceKind == 'velocity'
        ? p.join(_consumerRoot(sourceProfile), 'dropins', 'velocity')
        : _dropinsSource(sourceProfile, mods: sourceKind == 'mods');
    final sourceDir = Directory(source);
    sourceDir.createSync(recursive: true);

    final String targetSubdir = sourceKind == 'velocity'
        ? 'plugins'
        : sourceKind;
    final targetDir = Directory(
      p.join(_instanceDir(targetProfile, instance), targetSubdir),
    );
    targetDir.createSync(recursive: true);

    final List<String> copied = <String>[];
    final List<String> preserved = <String>[];
    final List<String> failed = <String>[];
    try {
      _withDropinSyncLock(targetProfile, instance, () {
        final AddonState addons = AddonState.read(
          _instanceDir(targetProfile, instance),
        );
        if (clean) {
          for (final File entity in _jarsIn(targetDir)) {
            if (!addons.protects('$targetSubdir/${p.basename(entity.path)}')) {
              entity.deleteSync();
            }
          }
        }

        final Map<String, String> synchronizedHashes = _loadDropinSyncHashes(
          targetProfile,
          instance,
          failed,
        );
        if (clean) {
          synchronizedHashes.removeWhere(
            (String key, String _) => key.startsWith('$targetSubdir/'),
          );
        }
        final List<File> jars = _jarsIn(sourceDir)
          ..sort(
            (File a, File b) =>
                p.basename(a.path).compareTo(p.basename(b.path)),
          );

        for (final File entity in jars) {
          try {
            final String jarName = p.basename(entity.path);
            final String syncKey = _dropinSyncJarKey(targetSubdir, jarName);
            if (addons.protects(syncKey)) {
              preserved.add(jarName);
              continue;
            }
            final String targetPath = p.join(targetDir.path, jarName);
            final String sourceHash = _sha256File(entity);
            if (preserveLocalChanges) {
              final DropinSyncDecision decision = _automaticDropinSyncDecision(
                sourceHash: sourceHash,
                targetPath: targetPath,
                synchronizedHash: synchronizedHashes[syncKey],
              );
              if (decision == DropinSyncDecision.preserveLocal) {
                preserved.add(jarName);
                continue;
              }
              if (decision == DropinSyncDecision.unchanged) {
                synchronizedHashes[syncKey] = sourceHash;
                continue;
              }
            }
            _copyDropinJar(entity, targetPath);
            synchronizedHashes[syncKey] = sourceHash;
            copied.add(jarName);
          } catch (e) {
            failed.add('${p.basename(entity.path)}: $e');
          }
        }

        _saveDropinSyncHashes(
          targetProfile,
          instance,
          synchronizedHashes,
          failed,
        );
      });
    } catch (e) {
      failed.add('dropin sync transaction failed: $e');
    }

    if (strict && failed.isNotEmpty) {
      throw _NativeCommandException(
        'Failed to sync ${failed.length} jar(s): ${failed.join('; ')}',
        1,
      );
    }

    return _DropinSyncReport(
      copiedJars: copied,
      preservedJars: preserved,
      failedJars: failed,
    );
  }

  _DropinSyncReport _syncOneDropinJarToInstance({
    required ConsumerProfile targetProfile,
    required String instance,
    required ConsumerProfile sourceProfile,
    required String sourceKind,
    required String sourceJarPath,
    required bool strict,
    required bool preserveLocalChanges,
  }) {
    if (!_instanceExists(targetProfile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }

    if (!_instanceSubscribesToDropinSource(
      targetProfile,
      instance,
      sourceProfile: sourceProfile,
      sourceKind: sourceKind,
    )) {
      return const _DropinSyncReport(
        copiedJars: <String>[],
        preservedJars: <String>[],
        failedJars: <String>[],
      );
    }

    final sourceFile = File(sourceJarPath);
    if (!sourceFile.existsSync()) {
      return const _DropinSyncReport(
        copiedJars: <String>[],
        preservedJars: <String>[],
        failedJars: <String>[],
      );
    }

    final String targetSubdir = sourceKind;
    final targetDir = Directory(
      p.join(_instanceDir(targetProfile, instance), targetSubdir),
    );
    targetDir.createSync(recursive: true);

    final List<String> copied = <String>[];
    final List<String> preserved = <String>[];
    final List<String> failed = <String>[];
    final String jarName = p.basename(sourceFile.path);
    try {
      _withDropinSyncLock(targetProfile, instance, () {
        if (AddonState.read(
          _instanceDir(targetProfile, instance),
        ).protects('$targetSubdir/$jarName')) {
          preserved.add(jarName);
          return;
        }
        final Map<String, String> synchronizedHashes = _loadDropinSyncHashes(
          targetProfile,
          instance,
          failed,
        );
        final String syncKey = _dropinSyncJarKey(targetSubdir, jarName);
        final String targetPath = p.join(targetDir.path, jarName);
        final String sourceHash = _sha256File(sourceFile);
        if (preserveLocalChanges) {
          final DropinSyncDecision decision = _automaticDropinSyncDecision(
            sourceHash: sourceHash,
            targetPath: targetPath,
            synchronizedHash: synchronizedHashes[syncKey],
          );
          if (decision == DropinSyncDecision.preserveLocal) {
            preserved.add(jarName);
          } else if (decision == DropinSyncDecision.unchanged) {
            synchronizedHashes[syncKey] = sourceHash;
          } else {
            _copyDropinJar(sourceFile, targetPath);
            synchronizedHashes[syncKey] = sourceHash;
            copied.add(jarName);
          }
        } else {
          _copyDropinJar(sourceFile, targetPath);
          synchronizedHashes[syncKey] = sourceHash;
          copied.add(jarName);
        }
        _saveDropinSyncHashes(
          targetProfile,
          instance,
          synchronizedHashes,
          failed,
        );
      });
    } catch (e) {
      failed.add('could not sync $jarName: $e');
    }

    if (strict && failed.isNotEmpty) {
      throw _NativeCommandException(
        'Failed to sync ${failed.length} jar(s): ${failed.join('; ')}',
        1,
      );
    }

    return _DropinSyncReport(
      copiedJars: copied,
      preservedJars: preserved,
      failedJars: failed,
    );
  }

  DropinSyncDecision _automaticDropinSyncDecision({
    required String sourceHash,
    required String targetPath,
    required String? synchronizedHash,
  }) {
    final FileSystemEntityType targetType = FileSystemEntity.typeSync(
      targetPath,
      followLinks: false,
    );
    if (targetType != FileSystemEntityType.notFound &&
        targetType != FileSystemEntityType.file) {
      return DropinSyncDecision.preserveLocal;
    }
    final String? targetHash = targetType == FileSystemEntityType.file
        ? _sha256File(File(targetPath))
        : null;
    return DropinSyncPolicy.decide(
      sourceHash: sourceHash,
      targetHash: targetHash,
      synchronizedHash: synchronizedHash,
    );
  }

  void _copyDropinJar(File sourceFile, String targetPath) {
    final FileStat sourceStat = sourceFile.statSync();
    final String temporaryPath =
        '$targetPath.next.$pid.${DateTime.now().microsecondsSinceEpoch}';
    final File temporary = File(temporaryPath);
    try {
      // Windows does not copy through a link.
      File(sourceFile.resolveSymbolicLinksSync()).copySync(temporaryPath);
      temporary.setLastModifiedSync(sourceStat.modified);
      final FileSystemEntityType targetType = FileSystemEntity.typeSync(
        targetPath,
        followLinks: false,
      );
      if (targetType == FileSystemEntityType.directory) {
        _deletePathEntity(targetPath, recursive: true);
      }
      try {
        temporary.renameSync(targetPath);
      } on FileSystemException {
        if (!Platform.isWindows ||
            FileSystemEntity.typeSync(targetPath, followLinks: false) ==
                FileSystemEntityType.notFound) {
          rethrow;
        }
        _deletePathEntity(targetPath, recursive: true);
        temporary.renameSync(targetPath);
      }
    } finally {
      temporary.deleteSyncSafe();
    }
  }

  T _withDropinSyncLock<T>(
    ConsumerProfile profile,
    String instance,
    T Function() operation,
  ) {
    final String lockPath = _dropinSyncLockPath(profile, instance);
    final FileSystemEntityType lockType = FileSystemEntity.typeSync(
      lockPath,
      followLinks: false,
    );
    if (lockType != FileSystemEntityType.notFound &&
        lockType != FileSystemEntityType.file) {
      throw FileSystemException(
        'Dropin sync lock is not a regular file',
        lockPath,
      );
    }
    final RandomAccessFile lockFile = File(
      lockPath,
    ).openSync(mode: FileMode.append);
    bool locked = false;
    try {
      lockFile.lockSync(FileLock.exclusive);
      locked = true;
      return operation();
    } finally {
      try {
        if (locked) {
          lockFile.unlockSync();
        }
      } finally {
        lockFile.closeSync();
      }
    }
  }

  Map<String, String> _loadDropinSyncHashes(
    ConsumerProfile profile,
    String instance,
    List<String> failures,
  ) {
    final String statePath = _dropinSyncStatePath(profile, instance);
    final FileSystemEntityType stateType = FileSystemEntity.typeSync(
      statePath,
      followLinks: false,
    );
    if (stateType == FileSystemEntityType.notFound) {
      return <String, String>{};
    }
    if (stateType != FileSystemEntityType.file) {
      failures.add('sync state is not a regular file: $statePath');
      return <String, String>{};
    }
    try {
      final Object? decoded = jsonDecode(File(statePath).readAsStringSync());
      if (decoded is! Map<String, dynamic> || decoded['schema'] != 1) {
        throw const FormatException('unsupported dropin sync state');
      }
      final Object? jarsValue = decoded['jars'];
      if (jarsValue is! Map<String, dynamic>) {
        throw const FormatException('missing dropin sync jar hashes');
      }
      final Map<String, String> hashes = <String, String>{};
      for (final MapEntry<String, dynamic> entry in jarsValue.entries) {
        final Object? value = entry.value;
        if (value is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) {
          hashes[entry.key] = value;
        }
      }
      return hashes;
    } catch (e) {
      failures.add('invalid dropin sync state: $e');
      return <String, String>{};
    }
  }

  void _saveDropinSyncHashes(
    ConsumerProfile profile,
    String instance,
    Map<String, String> hashes,
    List<String> failures,
  ) {
    final String statePath = _dropinSyncStatePath(profile, instance);
    final FileSystemEntityType stateType = FileSystemEntity.typeSync(
      statePath,
      followLinks: false,
    );
    if (stateType != FileSystemEntityType.notFound &&
        stateType != FileSystemEntityType.file) {
      failures.add('sync state is not a regular file: $statePath');
      return;
    }
    final List<String> jarNames = hashes.keys.toList(growable: false)..sort();
    final Map<String, String> sortedHashes = <String, String>{};
    for (final String jarName in jarNames) {
      sortedHashes[jarName] = hashes[jarName]!;
    }
    final String temporaryPath =
        '$statePath.next.$pid.${DateTime.now().microsecondsSinceEpoch}';
    final File temporary = File(temporaryPath);
    try {
      temporary.writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert(<String, Object>{'schema': 1, 'jars': sortedHashes})}\n',
        flush: true,
      );
      temporary.renameSync(statePath);
    } catch (e) {
      failures.add('could not save dropin sync state: $e');
    } finally {
      temporary.deleteSyncSafe();
    }
  }

  String _dropinSyncStatePath(ConsumerProfile profile, String instance) {
    return p.join(_instanceDir(profile, instance), '.multiplexor-dropins.json');
  }

  String _dropinSyncLockPath(ConsumerProfile profile, String instance) {
    return p.join(_instanceDir(profile, instance), '.multiplexor-dropins.lock');
  }

  String _dropinSyncJarKey(String targetSubdir, String jarName) {
    return '$targetSubdir/$jarName';
  }

  List<String> _instanceDropinSources(
    ConsumerProfile profile,
    String instance,
  ) {
    if (_instanceIsVelocity(profile, instance)) {
      return _instanceIsolated(profile, instance)
          ? const <String>[]
          : const <String>['velocity'];
    }
    if (_instanceIsolated(profile, instance)) {
      return const <String>[];
    }
    final Map<String, String> metadata = _serverSource(profile, instance);
    if (metadata.containsKey('dropin_sources')) {
      final Set<String> parsed = metadata['dropin_sources']!
          .split(',')
          .map((String value) => value.trim().toLowerCase())
          .where((String value) => value == 'mods' || value == 'plugins')
          .toSet();
      return <String>[
        if (parsed.contains('mods')) 'mods',
        if (parsed.contains('plugins')) 'plugins',
      ];
    }
    if (_instanceSourceType(profile, instance) == 'mohist') {
      return const <String>['mods', 'plugins'];
    }
    return <String>[_isPluginConsumer(profile) ? 'plugins' : 'mods'];
  }

  ConsumerProfile _dropinSourceProfile(
    ConsumerProfile targetProfile,
    String sourceKind,
  ) {
    return sourceKind == 'plugins' ? ConsumerProfile.plugin : targetProfile;
  }

  bool _instanceSubscribesToDropinSource(
    ConsumerProfile targetProfile,
    String instance, {
    required ConsumerProfile sourceProfile,
    required String sourceKind,
  }) {
    return _instanceDropinSources(
          targetProfile,
          instance,
        ).contains(sourceKind) &&
        _dropinSourceProfile(targetProfile, sourceKind) == sourceProfile;
  }

  _DropinSyncReport _syncSubscribedDropinsInstance(
    ConsumerProfile profile,
    String instance, {
    required bool clean,
    required bool strict,
    required bool preserveLocalChanges,
  }) {
    final List<String> copied = <String>[];
    final List<String> preserved = <String>[];
    final List<String> failed = <String>[];
    for (final String sourceKind in _instanceDropinSources(profile, instance)) {
      final ConsumerProfile sourceProfile = _dropinSourceProfile(
        profile,
        sourceKind,
      );
      final _DropinSyncReport report = _syncDropinSourceToInstance(
        targetProfile: profile,
        instance: instance,
        sourceProfile: sourceProfile,
        sourceKind: sourceKind,
        clean: clean,
        strict: false,
        preserveLocalChanges: preserveLocalChanges,
      );
      copied.addAll(report.copiedJars.map((String jar) => '$sourceKind/$jar'));
      preserved.addAll(
        report.preservedJars.map((String jar) => '$sourceKind/$jar'),
      );
      failed.addAll(
        report.failedJars.map((String failure) => '$sourceKind: $failure'),
      );
    }
    if (strict && failed.isNotEmpty) {
      throw _NativeCommandException(
        'Failed to sync ${failed.length} Mohist drop-in(s): ${failed.join('; ')}',
        1,
      );
    }
    return _DropinSyncReport(
      copiedJars: copied,
      preservedJars: preserved,
      failedJars: failed,
    );
  }

  List<({ConsumerProfile profile, String instance})> _dropinSubscribers(
    ConsumerProfile sourceProfile,
    String sourceKind,
  ) {
    final List<({ConsumerProfile profile, String instance})> subscribers =
        <({ConsumerProfile profile, String instance})>[];
    for (final ConsumerProfile targetProfile in ConsumerProfile.values) {
      for (final String instance in _instanceNames(targetProfile)) {
        if (_instanceSubscribesToDropinSource(
          targetProfile,
          instance,
          sourceProfile: sourceProfile,
          sourceKind: sourceKind,
        )) {
          subscribers.add((profile: targetProfile, instance: instance));
        }
      }
    }
    return subscribers;
  }

  bool _instanceIsVelocity(ConsumerProfile profile, String instance) =>
      _instanceSourceType(profile, instance) == 'velocity';

  _DropinSyncReport _syncVelocityDropinsInstance(
    ConsumerProfile profile,
    String instance, {
    required bool clean,
    required bool strict,
    required bool preserveLocalChanges,
  }) {
    if (!_instanceIsVelocity(profile, instance)) {
      throw _NativeCommandException('Not a Velocity proxy: $instance', 2);
    }
    return _syncDropinSourceToInstance(
      targetProfile: profile,
      instance: instance,
      sourceProfile: profile,
      sourceKind: 'velocity',
      clean: clean,
      strict: strict,
      preserveLocalChanges: preserveLocalChanges,
    );
  }

  String _instanceSourceType(ConsumerProfile profile, String instance) {
    final source = _serverSource(profile, instance);
    return source['type']?.trim().toLowerCase() ?? 'custom';
  }

  /// Such as `Paper 26.3`, from what the server was created with.
  String? _installedVersion(ConsumerProfile profile, String instance) {
    final Map<String, String> source = _serverSource(profile, instance);
    final String? version = source['velocity_version'] ?? source['mc'];
    if (version == null || version.isEmpty) return null;
    return '${serverTypeLabel(source['type'] ?? 'custom', unknown: '')} $version'
        .trim();
  }

  String _instancePlatformPrimaryColor(String type) {
    return switch (type) {
      'purpur' => 'd',
      'paper' => 'b',
      'folia' => 'a',
      'canvas' => 'e',
      'leaf' => '2',
      'spigot' => '6',
      'forge' => 'c',
      'mohist' => '5',
      'fabric' => '9',
      'neoforge' => '6',
      _ => '7',
    };
  }

  String _instanceStyledMotd(
    ConsumerProfile profile,
    String instance,
    String type,
  ) {
    final platform = serverTypeLabel(type, unknown: 'Custom');
    final color = _instancePlatformPrimaryColor(type);
    final consumer = profile.shortName;
    final consumerLabel =
        '${consumer[0].toUpperCase()}${consumer.substring(1).toLowerCase()}';
    return '§$color§l$platform§8 » §f$instance§8 §o($consumerLabel)§r';
  }

  void _instanceSetMotd(ConsumerProfile profile, String instance, String motd) {
    final path = _instanceServerProperties(profile, instance);
    final file = File(path);
    if (!file.existsSync()) {
      file.createSync(recursive: true);
      file.writeAsStringSync('server-port=25565\n');
    }

    final lines = file.readAsLinesSync();
    var replaced = false;
    final next = <String>[];
    for (final raw in lines) {
      if (raw.trim().startsWith('motd=')) {
        next.add('motd=$motd');
        replaced = true;
      } else {
        next.add(raw);
      }
    }
    if (!replaced) {
      next.add('motd=$motd');
    }
    file.writeAsStringSync('${next.join('\n')}\n');
  }

  String? _instanceGetMotdRaw(ConsumerProfile profile, String instance) {
    final file = File(_instanceServerProperties(profile, instance));
    if (!file.existsSync()) {
      return null;
    }
    for (final raw in file.readAsLinesSync()) {
      final line = raw.trim();
      if (line.startsWith('motd=')) {
        return line.substring('motd='.length).trim();
      }
    }
    return null;
  }

  void _instanceApplyStyledMotd(
    ConsumerProfile profile,
    String instance, {
    required bool force,
  }) {
    if (_instanceIsVelocity(profile, instance)) return;
    if (!_instanceExists(profile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }

    _ensureLocalServerProperties(profile, instance);
    final current = _instanceGetMotdRaw(profile, instance);
    if (!force &&
        current != null &&
        current.isNotEmpty &&
        current != instance) {
      return;
    }

    final type = _instanceSourceType(profile, instance);
    final motd = _instanceStyledMotd(profile, instance, type);
    _instanceSetMotd(profile, instance, motd);
  }

  void _instanceStyleMotd(ConsumerProfile profile, String? target) {
    final normalized = target?.trim() ?? '';
    if (normalized == '--all') {
      for (final instance in _instanceNames(profile)) {
        _instanceApplyStyledMotd(profile, instance, force: true);
      }
      return;
    }

    final instance = normalized.isEmpty
        ? _currentInstance(profile)
        : normalized;
    if (instance == null || instance.isEmpty) {
      throw _NativeCommandException('No active instance set', 2);
    }
    _instanceApplyStyledMotd(profile, instance, force: true);
  }

  Map<String, String> _serverSource(ConsumerProfile profile, String instance) {
    final file = File(
      p.join(_instanceDir(profile, instance), '.server-source'),
    );
    if (!file.existsSync()) {
      return const <String, String>{};
    }

    final out = <String, String>{};
    for (final raw in file.readAsLinesSync()) {
      final line = raw.trim();
      if (line.isEmpty || !line.contains('=')) {
        continue;
      }
      final idx = line.indexOf('=');
      out[line.substring(0, idx)] = line.substring(idx + 1);
    }
    return out;
  }

  bool _instanceIsolated(ConsumerProfile profile, String instance) {
    final source = _serverSource(profile, instance);
    return source['isolated']?.toLowerCase().trim() == 'true';
  }

  /// Whether [instance] is locked. A locked instance refuses destructive
  /// operations (delete, factory reset) until unlocked with its PIN. This is a
  /// safety guard against accidental loss, not hard security: the lock lives in
  /// the plaintext `.server-source`, so anyone with filesystem access can edit
  /// it out. The PIN is stored salted+hashed so it is never written in clear.
  bool _instanceLocked(ConsumerProfile profile, String instance) {
    final source = _serverSource(profile, instance);
    return source['locked']?.toLowerCase().trim() == 'true';
  }

  String _hashPin(String pin, String salt) {
    return sha256.convert(utf8.encode('$salt:$pin')).toString();
  }

  String _newPinSalt() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  bool _instancePinMatches(
    ConsumerProfile profile,
    String instance,
    String pin,
  ) {
    final source = _serverSource(profile, instance);
    final salt = source['pin_salt'] ?? '';
    final hash = source['pin_hash'] ?? '';
    if (hash.isEmpty) {
      return false;
    }
    return _hashPin(pin, salt) == hash;
  }

  /// Throws if [name] is locked. [action] names the blocked verb for the
  /// message (e.g. 'deleted', 'reset').
  void _ensureUnlocked(
    ConsumerProfile profile,
    String name, {
    required String action,
  }) {
    if (_instanceLocked(profile, name)) {
      throw _NativeCommandException(
        'Instance "$name" is locked and cannot be $action. '
        'Unlock it first: instance unlock $name',
        2,
      );
    }
  }

  void _instanceLock(ConsumerProfile profile, String name, String pin) {
    final source = Map<String, String>.from(_serverSource(profile, name));
    final salt = _newPinSalt();
    source['locked'] = 'true';
    source['pin_salt'] = salt;
    source['pin_hash'] = _hashPin(pin, salt);
    _writeServerSource(_instanceDir(profile, name), fields: source);
  }

  void _instanceUnlock(ConsumerProfile profile, String name) {
    final source = Map<String, String>.from(_serverSource(profile, name));
    source.remove('locked');
    source.remove('pin_salt');
    source.remove('pin_hash');
    _writeServerSource(_instanceDir(profile, name), fields: source);
  }

  void _writeServerSource(
    String instanceDir, {
    required Map<String, String> fields,
  }) {
    final ordered = <String>[];
    for (final entry in fields.entries) {
      ordered.add('${entry.key}=${entry.value}');
    }
    File(
      p.join(instanceDir, '.server-source'),
    ).writeAsStringSync(ordered.join('\n'));
  }

  String _pluginSharedOpsFile(ConsumerProfile profile) {
    return p.join(
      _consumerRoot(profile),
      'shared-plugin-data',
      'ops',
      'ops.json',
    );
  }

  void _opsWarn(_NativeIoBuffer? io, String message) {
    final line = '[WARN] $message';
    if (io != null) {
      io.error(line);
      return;
    }
    stderr.writeln(line);
  }

  List<Map<String, dynamic>> _readOpsEntries(
    String filePath, {
    _NativeIoBuffer? io,
    String? contextLabel,
  }) {
    final file = File(filePath);
    if (!file.existsSync()) {
      return const <Map<String, dynamic>>[];
    }

    try {
      final raw = file.readAsStringSync();
      if (raw.trim().isEmpty) {
        return const <Map<String, dynamic>>[];
      }

      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        _opsWarn(
          io,
          'Invalid ops format in ${contextLabel ?? filePath}; expected JSON array. Treating as empty.',
        );
        return const <Map<String, dynamic>>[];
      }

      final out = <Map<String, dynamic>>[];
      for (final item in decoded) {
        if (item is Map) {
          out.add(Map<String, dynamic>.from(item));
        }
      }
      return out;
    } catch (e) {
      _opsWarn(
        io,
        'Could not parse ops file ${contextLabel ?? filePath}: $e. Treating as empty.',
      );
      return const <Map<String, dynamic>>[];
    }
  }

  String? _opsMergeKey(Map<String, dynamic> entry) {
    final uuid = entry['uuid']?.toString().trim();
    if (uuid != null && uuid.isNotEmpty) {
      return 'uuid:${uuid.toLowerCase()}';
    }
    final name = entry['name']?.toString().trim();
    if (name != null && name.isNotEmpty) {
      return 'name:${name.toLowerCase()}';
    }
    return null;
  }

  void _instanceEnsureSharedPluginOps(
    ConsumerProfile profile,
    String instance, {
    _NativeIoBuffer? io,
  }) {
    if (!_isPluginConsumer(profile) ||
        !_instanceExists(profile, instance) ||
        _instanceIsVelocity(profile, instance)) {
      return;
    }

    final sharedOpsPath = _pluginSharedOpsFile(profile);
    final sharedOpsFile = File(sharedOpsPath);
    sharedOpsFile.createSync(recursive: true);
    if (sharedOpsFile.readAsStringSync().trim().isEmpty) {
      sharedOpsFile.writeAsStringSync('[]\n');
    }

    final instanceOpsPath = p.join(_instanceDir(profile, instance), 'ops.json');
    final instanceOpsLinkedToShared =
        _isLink(instanceOpsPath) &&
        _resolveLinkTargetAbsolute(instanceOpsPath) == sharedOpsPath;

    final sharedEntries = _readOpsEntries(
      sharedOpsPath,
      io: io,
      contextLabel: 'shared ops',
    );
    final instanceEntries = instanceOpsLinkedToShared
        ? const <Map<String, dynamic>>[]
        : _readOpsEntries(
            instanceOpsPath,
            io: io,
            contextLabel: 'instance $instance ops',
          );

    final byKey = <String, Map<String, dynamic>>{};
    var unnamedCounter = 0;
    for (final source in <List<Map<String, dynamic>>>[
      sharedEntries,
      instanceEntries,
    ]) {
      for (final entry in source) {
        final key = _opsMergeKey(entry) ?? 'unnamed:${unnamedCounter++}';
        byKey[key] = Map<String, dynamic>.from(entry);
      }
    }

    final keys = byKey.keys.toList(growable: false)..sort();
    final merged = <Map<String, dynamic>>[];
    for (final key in keys) {
      final entry = byKey[key];
      if (entry != null) {
        merged.add(entry);
      }
    }

    sharedOpsFile.writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert(merged)}\n',
    );
    if (!instanceOpsLinkedToShared) {
      _replaceWithSymlink(
        instanceOpsPath,
        sharedOpsPath,
        allowWindowsFileCopy: false,
      );
    }
  }

  void _instanceEnsureRestartScript(ConsumerProfile profile, String instance) {
    if (_instanceIsVelocity(profile, instance)) return;
    final instanceDir = _instanceDir(profile, instance);
    final instanceDirectory = Directory(instanceDir);
    if (!instanceDirectory.existsSync()) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }

    final String scriptName = Platform.isWindows
        ? 'multiplexor-restart.cmd'
        : 'multiplexor-restart.sh';
    final scriptPath = p.join(instanceDir, scriptName);
    final restartLog = _runtimeRestartLogFile(profile, instance);
    Directory(p.dirname(restartLog)).createSync(recursive: true);

    if (Platform.isWindows) {
      final String restartOwnerToken = _newPinSalt();
      File(_runtimeRestartTokenFile(profile, instance))
        ..createSync(recursive: true)
        ..writeAsStringSync('$restartOwnerToken\n');
      final _SelfInvocation invocation = _selfInvocation(
        profile: profile,
        args: <String>[
          'runtime',
          'restart-worker',
          instance,
          restartOwnerToken,
        ],
      );
      final String command = <String>[
        invocation.executable,
        ...invocation.arguments,
      ].map(_windowsBatchQuote).join(' ');
      File(scriptPath).writeAsStringSync(
        <String>[
          '@echo off',
          'rem Generated by Multiplexor. Used by Minecraft /restart.',
          '$command >> ${_windowsBatchQuote(restartLog)} 2>&1',
          '',
        ].join('\r\n'),
      );
      File(p.join(instanceDir, 'multiplexor-restart.sh')).deleteSyncSafe();
      final File spigotConfig = File(p.join(instanceDir, 'spigot.yml'));
      if (_isPluginConsumer(profile) || spigotConfig.existsSync()) {
        _instanceConfigureSpigotRestartScript(spigotConfig, scriptName);
      }
      return;
    }
    File(p.join(instanceDir, 'multiplexor-restart.cmd')).deleteSyncSafe();

    final restartCommand = _selfInvocationCommand(
      profile: profile,
      args: <String>['runtime', 'resume-restart', instance],
    );
    final restartPendingFile = _runtimeRestartPendingFile(profile, instance);
    final String restartCancelledFile = _runtimeRestartCancelledFile(
      profile,
      instance,
    );
    final waitScript = <String>[
      'printf "%s %s\\n" "\$(date)" '
          '${_shellQuote('Restart requested for ${profile.shortName}/$instance')}',
      'date > ${_shellQuote(restartPendingFile)}',
      'i=0',
      'while command -v tmux >/dev/null 2>&1 && '
          'tmux has-session -t ${_shellQuote(_tmuxTarget(_tmuxSessionName(profile, instance)))} '
          '>/dev/null 2>&1 && [ "\$i" -lt 180 ]; do',
      '  i=\$((i + 1))',
      '  sleep 1',
      'done',
      // A stop clears the marker and stamps the cancel, which also covers a
      // marker written above after the stop finished. The pause lets a stop
      // that saw the JVM exit finish.
      'sleep 2',
      'if [ ! -f ${_shellQuote(restartPendingFile)} ] || '
          '[ -f ${_shellQuote(restartCancelledFile)} ]; then',
      '  printf "%s %s\\n" "\$(date)" '
          '${_shellQuote('Restart cancelled for ${profile.shortName}/$instance')}',
      '  exit 0',
      'fi',
      'cd ${_shellQuote(context.rootDir)} || exit 1',
      'exec $restartCommand',
    ].join('\n');

    final script = <String>[
      '#!/bin/sh',
      '# Generated by Multiplexor. Used by Minecraft /restart.',
      'LOG=${_shellQuote(restartLog)}',
      'if command -v nohup >/dev/null 2>&1; then',
      '  nohup sh -c ${_shellQuote(waitScript)} '
          '>> "\$LOG" 2>&1 < /dev/null &',
      'else',
      '  sh -c ${_shellQuote(waitScript)} >> "\$LOG" 2>&1 < /dev/null &',
      'fi',
      'exit 0',
      '',
    ].join('\n');

    _writeTextAtomic(File(scriptPath), script);
    final ProcessResult chmod = Process.runSync('chmod', <String>[
      '755',
      scriptPath,
    ]);
    if (chmod.exitCode != 0) {
      throw _NativeCommandException(
        'Failed to make restart script executable: ${chmod.stderr}',
        1,
      );
    }

    final spigotConfig = File(p.join(instanceDir, 'spigot.yml'));
    if (_isPluginConsumer(profile) || spigotConfig.existsSync()) {
      _instanceConfigureSpigotRestartScript(spigotConfig, './$scriptName');
    }
  }

  void _instanceConfigureSpigotRestartScript(
    File spigotConfig,
    String restartScript,
  ) {
    final NetworkConfigDocument document = NetworkConfigDocument(
      NetworkConfigFormat.yaml,
      spigotConfig.existsSync() ? spigotConfig.readAsStringSync() : '',
    );
    if (document.value('settings.restart-script') == restartScript) return;
    document.set('settings.restart-script', restartScript);
    _writeTextAtomic(spigotConfig, document.render());
  }

  void _instanceCreateBlank(
    ConsumerProfile profile,
    String name, {
    bool proxy = false,
    bool retainCreationOwner = false,
    bool isolated = false,
    String? creationToken,
    _NativeIoBuffer? io,
  }) {
    if (name.trim().isEmpty ||
        p.basename(name) != name ||
        p.windows.basename(name) != name ||
        name == '.' ||
        name == '..') {
      throw _NativeCommandException('Instance name required', 2);
    }
    if (Platform.isWindows &&
        (_isWindowsReservedFileName(name) ||
            name.endsWith('.') ||
            name.endsWith(' '))) {
      throw _NativeCommandException(
        'Instance name is not valid on Windows: $name',
        2,
      );
    }

    final instancePath = _instanceDir(profile, name);
    final existingType = FileSystemEntity.typeSync(
      instancePath,
      followLinks: false,
    );
    if (existingType != FileSystemEntityType.notFound) {
      throw _NativeCommandException(
        'Instance path already exists and was not changed: $name',
        2,
      );
    }
    _ensureSessionNameFree(profile, name);
    final String ownerToken = creationToken ?? _newPinSalt();
    if (!RegExp(r'^[0-9a-f]{32,128}$').hasMatch(ownerToken)) {
      throw _NativeCommandException('Invalid instance creation token', 2);
    }
    final Directory dir = Directory(instancePath)..createSync();
    final File owner = File(p.join(dir.path, _instanceCreationOwnerFile));
    try {
      owner.createSync(exclusive: true);
      final RandomAccessFile ownerHandle = owner.openSync(
        mode: FileMode.writeOnly,
      );
      try {
        ownerHandle.writeStringSync('$ownerToken\n');
        ownerHandle.flushSync();
      } finally {
        ownerHandle.closeSync();
      }

      final String dropinSubdir = _isPluginConsumer(profile)
          ? 'plugins'
          : 'mods';
      Directory(p.join(dir.path, dropinSubdir)).createSync();
      Directory(p.join(dir.path, 'logs')).createSync();

      if (proxy) {
        _writeServerSource(
          dir.path,
          fields: <String, String>{
            'type': 'velocity',
            if (isolated) 'isolated': 'true',
          },
        );
        File(
          p.join(dir.path, 'velocity.toml'),
        ).writeAsStringSync('bind = "127.0.0.1:25565"\n');
        Directory(
          p.join(_consumerRoot(profile), 'dropins', 'velocity'),
        ).createSync(recursive: true);
        if (!retainCreationOwner) owner.deleteSync();
        return;
      }

      final File properties = File(p.join(dir.path, 'server.properties'));
      properties.writeAsStringSync('server-port=25565\n');

      File(p.join(dir.path, 'eula.txt')).writeAsStringSync('eula=true\n');
      _instanceApplyStyledMotd(profile, name, force: true);

      // Isolated instances skip every shared-state hook: no Iris pack symlink,
      // no shared ops merge. Per-instance config still localizes (it's not
      // shared across instances).
      if (!isolated && _isPluginConsumer(profile)) {
        _irisPacksLinkInstance(profile, name);
      }
      _configLinkInstance(profile, name);
      _instanceEnsureRestartScript(profile, name);
      if (!isolated) {
        _instanceEnsureSharedPluginOps(profile, name, io: io);
      } else {
        _writeServerSource(
          dir.path,
          fields: const <String, String>{'isolated': 'true'},
        );
      }
      if (!retainCreationOwner) owner.deleteSync();
    } catch (_) {
      _deleteOwnedPartialInstance(instancePath, ownerToken);
      rethrow;
    }
  }

  static const String _instanceCreationOwnerFile = '.multiplexor-create-owner';

  bool _deleteOwnedPartialInstance(String instancePath, String ownerToken) {
    if (FileSystemEntity.typeSync(instancePath, followLinks: false) !=
        FileSystemEntityType.directory) {
      return false;
    }
    final String markerPath = p.join(instancePath, _instanceCreationOwnerFile);
    if (FileSystemEntity.typeSync(markerPath, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    try {
      if (File(markerPath).readAsStringSync().trim() != ownerToken) {
        return false;
      }
      _deletePathEntity(instancePath, recursive: true);
      return FileSystemEntity.typeSync(instancePath, followLinks: false) ==
          FileSystemEntityType.notFound;
    } on FileSystemException {
      return false;
    }
  }

  /// Copies a stopped server under a new name. The copy gets its own server,
  /// query and RCON ports and its own RCON password, and it starts unlocked.
  Future<void> _instanceClone(
    ConsumerProfile profile,
    String source,
    String targetName, {
    _NativeIoBuffer? io,
  }) async {
    final String target = _validateSimpleName(targetName, label: 'instance');
    _ensureNetworkDetached(profile, source, action: 'clone');
    _ensureGameInstance(profile, source, 'clone');
    if (!_instanceExists(profile, source)) {
      throw _NativeCommandException('Source instance not found: $source', 2);
    }
    final Directory targetDir = Directory(_instanceDir(profile, target));
    if (FileSystemEntity.typeSync(targetDir.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw _NativeCommandException('Destination already exists: $target', 2);
    }
    _ensureSessionNameFree(profile, target);
    if (await _recoveryIsRunning(profile, source) ||
        _runtimeRestartPending(profile, source)) {
      throw _NativeCommandException('Stop $source before cloning it.', 2);
    }

    try {
      final Directory sourceDir = Directory(_instanceDir(profile, source));
      await _copyServer(sourceDir, targetDir);
      _retargetInternalLinks(targetDir, from: sourceDir.path);
      final bool isolated = _instanceIsolated(profile, target);
      if (!isolated && _isPluginConsumer(profile)) {
        _irisPacksLinkInstance(profile, target);
      }
      _configLinkInstance(profile, target);
      _instanceUnlock(profile, target);
      await _instanceAssignCloneIdentity(profile, source, target);
      _instanceEnsureRestartScript(profile, target);
      if (!isolated) {
        _instanceEnsureSharedPluginOps(profile, target, io: io);
      }
    } catch (_) {
      await deletePath(targetDir.path);
      rethrow;
    }
  }

  Future<void> _instanceAssignCloneIdentity(
    ConsumerProfile profile,
    String source,
    String target,
  ) async {
    _instanceMovePorts(
      profile,
      target,
      await _findAvailableServerPort(profile, target),
    );
    if ((_instanceGetProperty(profile, target, 'rcon.password') ?? '')
        .isNotEmpty) {
      _instanceSetProperties(profile, target, <String, String>{
        'rcon.password': _newRconPassword(),
      });
    }
    _instanceRenameStyledMotd(profile, source, target);
  }

  /// Moves the query and RCON ports along with the server's.
  void _instanceMovePorts(ConsumerProfile profile, String instance, int port) {
    _instanceSetServerPort(profile, instance, port);
    _instanceSetProperties(profile, instance, <String, String>{
      if (_instanceGetProperty(profile, instance, 'query.port') != null)
        'query.port': '$port',
      if (_instanceGetProperty(profile, instance, 'rcon.port') != null)
        'rcon.port': '${port + (port + 10000 <= 65535 ? 10000 : -10000)}',
    });
  }

  void _instanceRenameStyledMotd(
    ConsumerProfile profile,
    String source,
    String target,
  ) {
    // Servers drop the closing reset code when they rewrite the file.
    String? plain(String? motd) => motd?.replaceFirst(RegExp(r'§r$'), '');
    if (plain(_instanceGetMotdRaw(profile, target)) ==
        plain(
          _instanceStyledMotd(
            profile,
            source,
            _instanceSourceType(profile, target),
          ),
        )) {
      _instanceApplyStyledMotd(profile, target, force: true);
    }
  }

  /// Links with an absolute target inside [from] would make the copy read and
  /// write the files of the server it was copied from.
  void _retargetInternalLinks(Directory copy, {required String from}) {
    for (final FileSystemEntity entity in copy.listSync(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is! Link) continue;
      final String target = entity.targetSync();
      if (p.isWithin(from, target)) {
        entity.updateSync(p.join(copy.path, p.relative(target, from: from)));
      }
    }
  }

  Future<void> _instanceDelete(
    ConsumerProfile profile,
    String name, {
    _NativeIoBuffer? io,
  }) => _withNetworkOperation(() async {
    final instancePath = _instanceDir(profile, name);
    final existingType = FileSystemEntity.typeSync(
      instancePath,
      followLinks: false,
    );
    if (existingType == FileSystemEntityType.notFound) {
      throw _NativeCommandException('Instance not found: $name', 2);
    }
    _ensureUnlocked(profile, name, action: 'deleted');

    await _networkDetachForDeletion(
      profile,
      name,
      io ?? _NativeIoBuffer(stream: false),
    );

    if (await _runtimeRunning(profile, name, fresh: true)) {
      await _runtimeStop(profile, name, io ?? _NativeIoBuffer(stream: false));
    }

    await deletePath(instancePath);
    File(_runtimeServerPidFile(profile, name)).deleteSyncSafe();
    File(_runtimeRestartPendingFile(profile, name)).deleteSyncSafe();
    File(_runtimeRestartCancelledFile(profile, name)).deleteSyncSafe();
    File(_runtimeHostPidFile(profile, name)).deleteSyncSafe();
    File(_runtimeHostTokenFile(profile, name)).deleteSyncSafe();
    File(_runtimeHostOwnerFile(profile, name)).deleteSyncSafe();
    File(_runtimeInputFile(profile, name)).deleteSyncSafe();
    File(_runtimeRestartTokenFile(profile, name)).deleteSyncSafe();
    File(_runtimeLogFile(profile, name)).deleteSyncSafe();
    File(_runtimeRestartLogFile(profile, name)).deleteSyncSafe();

    final active = _currentInstance(profile);
    if (active == name) {
      File(_activeInstanceFile(profile)).deleteSyncSafe();
      _deletePathEntity(_activeInstanceLink(profile), recursive: false);
      _deletePathEntity(_rootActiveInstanceLink(), recursive: false);
    }
  });

  Future<void> _instanceDeleteAll(
    ConsumerProfile profile, {
    required bool interactive,
    _NativeIoBuffer? io,
  }) => _withNetworkOperation(() async {
    final entriesDir = Directory(_instancesDir(profile));
    final List<FileSystemEntity> entries = entriesDir.existsSync()
        ? entriesDir.listSync(recursive: false, followLinks: false)
        : <FileSystemEntity>[];
    final names =
        entries.map((entry) => p.basename(entry.path)).toList(growable: false)
          ..sort();

    if (interactive &&
        names.isNotEmpty &&
        !_confirmLine('Delete all ${names.length} server instances?')) {
      throw _NativeCommandException('Delete cancelled', 1);
    }

    if (profile == ConsumerProfile.plugin) {
      final Set<String> deleting = names
          .where((String name) => !_instanceLocked(profile, name))
          .toSet();
      for (final NetworkDefinition network in _networkStore.list()) {
        if (deleting.contains(network.proxy) ||
            !_instanceExists(profile, network.proxy) ||
            network.members.every(
              (NetworkMember member) =>
                  deleting.contains(member.instance) ||
                  !_instanceExists(member.consumer, member.instance),
            )) {
          await _networkStop(network, io ?? _NativeIoBuffer(stream: false));
          _networkStore.delete(network.name);
        }
      }
    }

    if (entries.isEmpty) return;
    final active = _currentInstance(profile);
    var activeDeleted = false;
    for (final String instance in names) {
      if (_instanceLocked(profile, instance)) {
        stdout.writeln('[SKIP] $instance is locked; left untouched');
        continue;
      }
      await _instanceDelete(profile, instance, io: io);
      if (instance == active) {
        activeDeleted = true;
      }
    }

    // Only clear the active markers if the instance they point at was actually
    // removed; a surviving locked instance keeps its active status.
    if (active == null || activeDeleted) {
      File(_activeInstanceFile(profile)).deleteSyncSafe();
      _deletePathEntity(_activeInstanceLink(profile), recursive: false);
      _deletePathEntity(_rootActiveInstanceLink(), recursive: false);
    }
  });

  Future<void> _instanceReset(
    ConsumerProfile profile,
    String name,
    _NativeIoBuffer io,
  ) async {
    _ensureNetworkDetached(profile, name, action: 'reset');
    _ensureGameInstance(profile, name, 'reset');
    if (!_instanceExists(profile, name)) {
      throw _NativeCommandException('Instance not found: $name', 2);
    }
    _ensureUnlocked(profile, name, action: 'reset');

    if (await _runtimeRunning(profile, name, fresh: true)) {
      await _runtimeStop(profile, name, io);
    }
    // A pending /restart relaunch must not race the reset.
    _runtimeCancelRestart(profile, name);

    final bool wasIsolated = _instanceIsolated(profile, name);
    final instancePath = _instanceDir(profile, name);
    final backupPath =
        '$instancePath.reset-backup.${DateTime.now().millisecondsSinceEpoch}';

    // A sibling rename only fails on an open handle or a permission problem.
    // Copy-then-delete would hit the same problem partway through and lose
    // files, so stop here with the instance untouched.
    try {
      await _renameDirectory(instancePath, backupPath);
    } on FileSystemException catch (error) {
      throw _NativeCommandException(
        'Failed to reset $name: could not move its folder, so nothing changed. '
        'Close anything using its files and try again. ($error)',
        1,
      );
    }

    try {
      _instanceCreateBlank(profile, name, isolated: wasIsolated, io: io);
      await _restoreFactoryArtifactsFromBackup(
        profile,
        name,
        backupPath: backupPath,
      );
      // Factory reset rewrites server.properties to defaults, which drops the
      // MOTD. _instanceCreateBlank already applied a styled MOTD, but it ran
      // before .server-source was restored, so it fell back to the 'custom'
      // type and produced a generic gray MOTD. Now that the real server type is
      // restored, re-apply so the MOTD matches the server (e.g. Purpur).
      _instanceApplyStyledMotd(profile, name, force: true);
      _instanceEnsureRestartScript(profile, name);
      if (!wasIsolated) {
        _instanceEnsureSharedPluginOps(profile, name, io: io);
      }
    } catch (e) {
      try {
        await deletePath(instancePath);
        await _renameDirectory(backupPath, instancePath);
      } on FileSystemException catch (restoreError) {
        throw _NativeCommandException(
          'Failed to reset $name: $e\n'
          'Could not restore it: $restoreError\n'
          'Its original files are in $backupPath',
          1,
        );
      }
      if (e is _NativeCommandException) {
        rethrow;
      }
      throw _NativeCommandException('Failed to reset $name: $e', 1);
    }

    // The reset is finished here. A failed delete may have removed part of the
    // backup, including .server-source, so restoring from it would damage the
    // instance. Keep the new instance and report the leftover instead.
    try {
      await _resetBackupDeleter(backupPath);
    } on FileSystemException catch (error) {
      io.error(
        '[WARN] Reset $name, but could not delete its old files at $backupPath: '
        '$error',
      );
    }
  }

  Future<void> _renameDirectory(String from, String to) async {
    for (int attempt = 1; attempt <= 3; attempt++) {
      try {
        Directory(from).renameSync(to);
        return;
      } on FileSystemException {
        if (attempt == 3) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 75 * attempt));
      }
    }
  }

  Future<void> _restoreFactoryArtifactsFromBackup(
    ConsumerProfile profile,
    String instance, {
    required String backupPath,
  }) async {
    final backupDir = Directory(backupPath);
    if (!backupDir.existsSync()) {
      return;
    }

    final targetDir = _instanceDir(profile, instance);
    for (final entity in backupDir.listSync(
      recursive: false,
      followLinks: false,
    )) {
      final base = p.basename(entity.path);
      final baseLower = base.toLowerCase();
      final isDir = entity is Directory;
      if (_shouldFactoryResetRootEntry(baseLower, isDirectory: isDir)) {
        continue;
      }

      final destination = p.join(targetDir, base);
      if (entity is Directory) {
        await _copyServer(entity, Directory(destination));
      } else if (entity is File) {
        await entity.copy(destination);
      } else if (entity is Link) {
        _replaceWithSymlink(destination, entity.targetSync());
      }
    }
  }

  bool _shouldFactoryResetRootEntry(String name, {required bool isDirectory}) {
    if (isDirectory) {
      if (name == 'plugins' ||
          name == 'mods' ||
          name == 'logs' ||
          name == 'config' ||
          name == 'crash-reports') {
        return true;
      }
      return name == 'world' || name.startsWith('world_');
    }

    if (name.endsWith('.yml') || name.endsWith('.yaml')) {
      return true;
    }

    return name == AddonState.filename ||
        name == 'server.properties' ||
        name == 'eula.txt' ||
        name == 'ops.json' ||
        name == 'whitelist.json' ||
        name == 'banned-ips.json' ||
        name == 'banned-players.json' ||
        name == 'usercache.json';
  }

  void _instanceActivate(ConsumerProfile profile, String name) {
    if (!_instanceExists(profile, name)) {
      throw _NativeCommandException('Instance not found: $name', 2);
    }

    final activeFile = File(_activeInstanceFile(profile));
    activeFile
      ..createSync(recursive: true)
      ..writeAsStringSync('$name\n');

    _replaceWithSymlink(
      _activeInstanceLink(profile),
      _instanceDir(profile, name),
    );
    _replaceWithSymlink(_rootActiveInstanceLink(), _instanceDir(profile, name));
  }

  /// Jars and links to jars. Following links while listing would keep their
  /// targets open on Windows, so that nothing can replace them.
  static List<File> _jarsIn(Directory directory) => <File>[
    for (final FileSystemEntity entity in directory.listSync(
      followLinks: false,
    ))
      if (entity.path.toLowerCase().endsWith('.jar') &&
          FileSystemEntity.isFileSync(entity.path))
        File(entity.path),
  ];

  String? _findCachedJar(
    ConsumerProfile profile, {
    required String type,
    required String mc,
    bool allowLatestFallback = true,
  }) {
    final dir = Directory(_buildDir(profile, type));
    if (!dir.existsSync()) {
      return null;
    }

    final jars =
        _jarsIn(dir)
            .where(
              (File file) =>
                  inferServerMinecraftVersion(
                    serverType: type,
                    jarPaths: <String>[file.path],
                  ) ==
                  mc,
            )
            .toList(growable: false)
          ..sort(
            (a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()),
          );

    if (jars.isNotEmpty) {
      return jars.first.path;
    }

    if (allowLatestFallback) {
      final latest = File(p.join(dir.path, 'latest.jar'));
      if (latest.existsSync()) {
        return latest.path;
      }
    }

    return null;
  }

  String? _buildLatestJarPath(ConsumerProfile profile, String type) {
    final dir = Directory(_buildDir(profile, type));
    if (!dir.existsSync()) {
      return null;
    }

    final latest = File(p.join(dir.path, 'latest.jar'));
    if (latest.existsSync()) {
      return latest.path;
    }

    final List<File> jars = _jarsIn(dir)
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));

    return jars.isEmpty ? null : jars.first.path;
  }

  bool _instanceExists(ConsumerProfile profile, String name) {
    return Directory(_instanceDir(profile, name)).existsSync();
  }

  List<String> _instanceNames(ConsumerProfile profile) {
    final dir = Directory(_instancesDir(profile));
    if (!dir.existsSync()) {
      return const <String>[];
    }

    return dir
        .listSync()
        .whereType<Directory>()
        .map((d) => p.basename(d.path))
        .toList(growable: false)
      ..sort();
  }

  String? _currentInstance(ConsumerProfile profile) {
    final file = File(_activeInstanceFile(profile));
    if (!file.existsSync()) {
      return null;
    }
    final value = file.readAsStringSync().trim();
    return value.isEmpty ? null : value;
  }

  int _instanceGetServerPort(ConsumerProfile profile, String instance) {
    if (_instanceIsVelocity(profile, instance)) {
      return _velocityBind(profile, instance).port;
    }
    _ensureLocalServerProperties(profile, instance);
    final file = File(_instanceServerProperties(profile, instance));
    for (final raw in file.readAsLinesSync()) {
      final line = raw.trim();
      if (!line.startsWith('server-port=')) {
        continue;
      }
      final value = line.substring('server-port='.length).trim();
      final port = int.tryParse(value);
      if (port != null && port >= 1 && port <= 65535) {
        return port;
      }
    }
    return 25565;
  }

  String _instanceGetServerIp(ConsumerProfile profile, String instance) {
    if (_instanceIsVelocity(profile, instance)) {
      return _velocityBind(profile, instance).host;
    }
    _ensureLocalServerProperties(profile, instance);
    final file = File(_instanceServerProperties(profile, instance));
    for (final raw in file.readAsLinesSync()) {
      final line = raw.trim();
      if (!line.startsWith('server-ip=')) {
        continue;
      }
      final value = line.substring('server-ip='.length).trim();
      if (value.isNotEmpty) {
        return value;
      }
    }
    return '127.0.0.1';
  }

  /// Reads a single `key=value` from the instance's server.properties, or null.
  String? _instanceGetProperty(
    ConsumerProfile profile,
    String instance,
    String key,
  ) {
    final file = File(_instanceServerProperties(profile, instance));
    if (!file.existsSync()) {
      return null;
    }
    final prefix = '$key=';
    for (final raw in file.readAsLinesSync()) {
      final line = raw.trim();
      if (line.startsWith('#') || !line.startsWith(prefix)) {
        continue;
      }
      return line.substring(prefix.length).trim();
    }
    return null;
  }

  void _instanceSetProperties(
    ConsumerProfile profile,
    String instance,
    Map<String, String> values,
  ) {
    _ensureGameInstance(profile, instance, 'set server properties');
    _ensureLocalServerProperties(profile, instance);
    final File file = File(_instanceServerProperties(profile, instance));
    final List<String> lines = file.readAsLinesSync();
    final Set<String> remaining = values.keys.toSet();
    final List<String> next = <String>[];

    for (final String raw in lines) {
      final String trimmed = raw.trim();
      if (trimmed.startsWith('#') || !trimmed.contains('=')) {
        next.add(raw);
        continue;
      }
      final String key = trimmed.substring(0, trimmed.indexOf('='));
      final String? value = values[key];
      if (value == null) {
        next.add(raw);
        continue;
      }
      if (remaining.remove(key)) {
        next.add('$key=$value');
      }
    }
    for (final String key in remaining) {
      next.add('$key=${values[key]}');
    }
    _writeTextAtomic(file, '${next.join('\n')}\n');
  }

  /// Enables RCON in server.properties so Windows can issue lifecycle and
  /// gameplay commands without tmux. Paper-family instances also use it for
  /// dashboard TPS. A user-set rcon.port / rcon.password is preserved.
  void _ensureRconConfigured(ConsumerProfile profile, String instance) {
    if (_instanceIsVelocity(profile, instance)) return;
    if (!_isPluginConsumer(profile) && !Platform.isWindows) {
      return;
    }
    _ensureLocalServerProperties(profile, instance);
    final file = File(_instanceServerProperties(profile, instance));
    final lines = file.readAsLinesSync();

    int indexOfKey(String key) {
      final prefix = '$key=';
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i].trim();
        if (!line.startsWith('#') && line.startsWith(prefix)) {
          return i;
        }
      }
      return -1;
    }

    String? valueOf(int index) {
      if (index < 0) {
        return null;
      }
      final line = lines[index].trim();
      final eq = line.indexOf('=');
      return eq < 0 ? '' : line.substring(eq + 1).trim();
    }

    var changed = false;
    void setKey(String key, String value) {
      final idx = indexOfKey(key);
      if (idx < 0) {
        lines.add('$key=$value');
      } else {
        lines[idx] = '$key=$value';
      }
      changed = true;
    }

    if (valueOf(indexOfKey('enable-rcon')) != 'true') {
      setKey('enable-rcon', 'true');
    }
    // Keep chat clean: TPS polling should not echo to ops.
    if (valueOf(indexOfKey('broadcast-rcon-to-ops')) != 'false') {
      setKey('broadcast-rcon-to-ops', 'false');
    }
    final existingPort = valueOf(indexOfKey('rcon.port'));
    // 25575 is the vanilla default shared by every fresh server.properties, so
    // treat it (and empty/0) as "needs a unique port" — otherwise instances
    // collide on the same RCON port when run together. A deliberately-set,
    // non-default port is preserved.
    if (existingPort == null ||
        existingPort.isEmpty ||
        existingPort == '0' ||
        existingPort == '25575') {
      final serverPort = _instanceGetServerPort(profile, instance);
      final rconPort = serverPort + 10000 <= 65535
          ? serverPort + 10000
          : serverPort - 10000;
      setKey('rcon.port', '$rconPort');
    }
    final existingPassword = valueOf(indexOfKey('rcon.password'));
    if (existingPassword == null || existingPassword.isEmpty) {
      setKey('rcon.password', _newRconPassword());
    }

    if (changed) {
      _writeTextAtomic(file, '${lines.join('\n')}\n');
    }
  }

  String _newRconPassword() {
    final rng = Random.secure();
    final bytes = List<int>.generate(12, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  Future<bool> _instanceSendRconCommand(
    ConsumerProfile profile,
    String instance,
    String command,
  ) async => await _instanceRconCommand(profile, instance, command) != null;

  Future<String?> _instanceRconCommand(
    ConsumerProfile profile,
    String instance,
    String command,
  ) async {
    if (_instanceIsVelocity(profile, instance)) return null;
    final String? portRaw = _instanceGetProperty(
      profile,
      instance,
      'rcon.port',
    );
    final String? password = _instanceGetProperty(
      profile,
      instance,
      'rcon.password',
    );
    final String? enabled = _instanceGetProperty(
      profile,
      instance,
      'enable-rcon',
    );
    final int? port = portRaw == null ? null : int.tryParse(portRaw);
    if (enabled?.toLowerCase() != 'true' ||
        port == null ||
        password == null ||
        password.isEmpty) {
      return null;
    }
    final String configuredHost = _instanceGetServerIp(profile, instance);
    final String host = configuredHost == '0.0.0.0' || configuredHost == '::'
        ? '127.0.0.1'
        : configuredHost;
    return _rconPool.command(
      host,
      port,
      password,
      command,
      timeout: const Duration(seconds: 2),
    );
  }

  /// Queries live TPS over RCON. Null when RCON is unreachable, the server is
  /// not Paper-family, or the response can't be parsed.
  Future<double?> _instanceQueryTps(
    ConsumerProfile profile,
    String instance,
  ) async {
    if (!_isPluginConsumer(profile) || _instanceIsVelocity(profile, instance)) {
      return null;
    }
    final portRaw = _instanceGetProperty(profile, instance, 'rcon.port');
    final password = _instanceGetProperty(profile, instance, 'rcon.password');
    final enabled = _instanceGetProperty(profile, instance, 'enable-rcon');
    if (enabled?.toLowerCase() != 'true' ||
        portRaw == null ||
        password == null ||
        password.isEmpty) {
      return null;
    }
    final port = int.tryParse(portRaw);
    if (port == null) {
      return null;
    }
    final host = _instanceGetServerIp(profile, instance);
    final response = await _rconPool.command(
      host == '0.0.0.0' ? '127.0.0.1' : host,
      port,
      password,
      'tps',
      timeout: const Duration(milliseconds: 900),
    );
    return parseTps(response);
  }

  /// Emits one tab-separated line per instance with live metrics for the
  /// dashboard: name, state, port, locked, players, max, version, tps,
  /// isolation, uptimeSeconds, cpuPercent, rssBytes, logPath, latencyMs,
  /// remote resource counters, then local macOS packet counters.
  /// Running servers are pinged (and RCON-queried for TPS) concurrently with
  /// short timeouts, and every live server's resident set and CPU share come
  /// from a single batched `ps`; macOS network counters come from one batched
  /// `nettop`. Healthy local sweeps stay close to one second, with bounded
  /// probe and sampler timeouts preventing a stalled dashboard.
  ///
  /// The `cpuPercent` column is BSD `ps %cpu`: a lifetime average, not an
  /// instantaneous load reading.
  Future<int> _runtimeMetrics(
    ConsumerProfile profile,
    _NativeIoBuffer io,
  ) async {
    final names = _instanceNames(profile);
    final samples = await Future.wait(
      names.map((name) async {
        final state = await _runtimeStateOf(profile, name);
        final port = _instanceGetServerPort(profile, name);
        // Probe only fully-started servers. A starting server's accept
        // queue is stalled during world load, so probes just time out and
        // every abandoned connection surfaces as Netty setsockopt noise in
        // its console the moment it begins accepting.
        final live = state == RuntimeState.running;
        // Anything that is not stopped may still own a server process, so
        // uptime and the pid are worth resolving for those states too.
        final stopped = state == RuntimeState.stopped;
        // Launched here but awaited after the ping, so it may complete while
        // nothing is listening. An error at that moment goes to the root zone
        // and tears down the isolate, which would kill the wizard polling this
        // once a second, so it is consumed at the launch site.
        final Future<Duration?> uptimeFuture = stopped
            ? Future<Duration?>.value()
            : _runtimeUptime(profile, name).catchError((Object _) => null);
        MinecraftPingResult? ping;
        double? tps;
        if (live) {
          final host = _instanceGetServerIp(profile, name);
          final pingFuture = pingMinecraftServer(
            host == '0.0.0.0' ? '127.0.0.1' : host,
            port,
            timeout: const Duration(milliseconds: 900),
          );
          final tpsFuture = _instanceQueryTps(profile, name);
          ping = await pingFuture;
          tps = await tpsFuture;
        }
        final uptime = await uptimeFuture;
        return (
          name: name,
          state: state,
          port: port,
          locked: _instanceLocked(profile, name),
          isolated: _instanceIsolated(profile, name),
          ping: ping,
          tps: tps,
          uptime: uptime,
          pid: stopped ? null : _readPid(_runtimeServerPidFile(profile, name)),
          logPath: _runtimeLogFile(profile, name),
        );
      }),
    );

    final List<int> pids = <int>[
      for (final sample in samples)
        if (sample.pid != null) sample.pid!,
    ];
    final Future<Map<int, PsStat>> psFuture = _sampleProcessStats(pids);
    final Future<Map<int, ProcessNetworkCounters>> networkFuture =
        _sampleProcessNetworkStats(pids);
    final Map<int, PsStat> psStats = await psFuture;
    final Map<int, ProcessNetworkCounters> networkStats = await networkFuture;

    for (final sample in samples) {
      final pid = sample.pid;
      final stat = pid != null ? psStats[pid] : null;
      final ProcessNetworkCounters? network = pid == null
          ? null
          : networkStats[pid];
      final ping = sample.ping;
      io.write(
        metricsTsvRow(
          name: sample.name,
          state: sample.state,
          locked: sample.locked,
          isolated: sample.isolated,
          port: sample.port,
          players: _instanceIsVelocity(profile, sample.name)
              ? null
              : ping?.online,
          maxPlayers: _instanceIsVelocity(profile, sample.name)
              ? null
              : ping?.max,
          version: ping?.versionName ?? _installedVersion(profile, sample.name),
          tps: sample.tps,
          uptimeSeconds: sample.uptime?.inSeconds,
          cpuPercent: stat?.cpuPercent,
          rssBytes: stat?.rssBytes,
          logPath: sample.logPath,
          latencyMs: ping?.latency.inMilliseconds,
          networkRxBytes: network?.rxBytes,
          networkTxBytes: network?.txBytes,
          networkRxPackets: network?.rxPackets,
          networkTxPackets: network?.txPackets,
        ),
      );
    }
    return 0;
  }

  /// Samples resident set size and CPU share for [pids] with a single
  /// batched `ps` call.
  ///
  /// Returns an empty map when there is nothing to sample, when `ps` writes
  /// nothing usable, or when the call does not finish within 900 ms. The
  /// timeout deliberately abandons the process rather than killing it: `ps`
  /// is a short-lived local read, so an orphan is harmless, and metrics must
  /// never be able to stall a dashboard refresh.
  Future<Map<int, PsStat>> _sampleProcessStats(List<int> pids) async {
    if (pids.isEmpty) {
      return const <int, PsStat>{};
    }
    if (Platform.isWindows) return WindowsProcessStats.instance.read(pids);
    try {
      final result = await Process.run(
        'ps',
        psArgsForPids(pids),
      ).timeout(const Duration(milliseconds: 900));
      // Exit code is ignored on purpose: BSD `ps` reports failure when any
      // requested pid has already exited, yet still prints the ones that
      // are alive. Parsing stdout keeps those readings.
      return parsePsOutput((result.stdout ?? '').toString());
    } on TimeoutException {
      return const <int, PsStat>{};
    } on ProcessException {
      return const <int, PsStat>{};
    }
  }

  /// Samples cumulative per-process byte and packet counters in one macOS
  /// `nettop` call. Other platforms deliberately return no reading: their
  /// zero-dependency process APIs do not expose trustworthy per-process
  /// network counters, and host-wide totals would be attributed to every
  /// server incorrectly.
  Future<Map<int, ProcessNetworkCounters>> _sampleProcessNetworkStats(
    List<int> pids,
  ) async {
    if (!Platform.isMacOS || pids.isEmpty) {
      return const <int, ProcessNetworkCounters>{};
    }
    try {
      final ProcessResult result = await Process.run(
        'nettop',
        nettopArgsForPids(pids),
      ).timeout(const Duration(milliseconds: 1200));
      return parseNettopOutput((result.stdout ?? '').toString());
    } on TimeoutException {
      return const <int, ProcessNetworkCounters>{};
    } on ProcessException {
      return const <int, ProcessNetworkCounters>{};
    }
  }

  void _instanceSetServerPort(
    ConsumerProfile profile,
    String instance,
    int port,
  ) {
    if (port < 1 || port > 65535) {
      throw _NativeCommandException('Port must be between 1 and 65535', 2);
    }

    if (_instanceIsVelocity(profile, instance)) {
      final ({String host, int port}) bind = _velocityBind(profile, instance);
      final File config = File(
        p.join(_instanceDir(profile, instance), 'velocity.toml'),
      );
      final String host = bind.host.contains(':')
          ? '[${bind.host}]'
          : bind.host;
      _writeTextAtomic(
        config,
        config.readAsStringSync().replaceFirst(
          RegExp(r'''^\s*bind\s*=\s*["'][^"']+["'].*$''', multiLine: true),
          'bind = "$host:$port"',
        ),
      );
      return;
    }

    _ensureLocalServerProperties(profile, instance);

    final file = File(_instanceServerProperties(profile, instance));
    final lines = file.readAsLinesSync();
    var replaced = false;

    final next = <String>[];
    for (final raw in lines) {
      if (raw.trim().startsWith('server-port=')) {
        next.add('server-port=$port');
        replaced = true;
      } else {
        next.add(raw);
      }
    }

    if (!replaced) {
      next.add('server-port=$port');
    }

    _writeTextAtomic(file, '${next.join('\n')}\n');
  }

  void _ensureGameInstance(
    ConsumerProfile profile,
    String instance,
    String action,
  ) {
    if (_instanceIsVelocity(profile, instance)) {
      throw _NativeCommandException(
        'Cannot $action a Velocity proxy. Use network commands.',
        2,
      );
    }
  }

  ({String host, int port}) _velocityBind(
    ConsumerProfile profile,
    String instance,
  ) {
    final File config = File(
      p.join(_instanceDir(profile, instance), 'velocity.toml'),
    );
    final RegExpMatch? match = config.existsSync()
        ? RegExp(
            r'''^\s*bind\s*=\s*["']([^"']+)["']\s*(?:#.*)?$''',
            multiLine: true,
          ).firstMatch(config.readAsStringSync())
        : null;
    final Uri? uri = match == null ? null : Uri.tryParse('tcp://${match[1]}');
    if (uri == null ||
        !uri.hasPort ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.host.isEmpty) {
      throw _NativeCommandException(
        'Invalid or missing Velocity bind for $instance',
        2,
      );
    }
    return (host: uri.host, port: uri.port);
  }

  void _ensureLocalServerProperties(ConsumerProfile profile, String instance) {
    _ensureGameInstance(profile, instance, 'use server properties for');
    final path = _instanceServerProperties(profile, instance);

    if (_isLink(path)) {
      final link = Link(path);
      final target = link.targetSync();
      final absoluteTarget = p.isAbsolute(target)
          ? target
          : p.normalize(p.join(p.dirname(path), target));
      final tmp = '$path.tmp.${DateTime.now().millisecondsSinceEpoch}';

      if (File(absoluteTarget).existsSync()) {
        File(absoluteTarget).copySync(tmp);
      } else {
        File(tmp).createSync(recursive: true);
      }

      link.deleteSync();
      File(tmp).renameSync(path);
    }

    final file = File(path);
    if (!file.existsSync()) {
      file.writeAsStringSync('motd=$instance\nserver-port=25565\n');
    }
  }

  bool _isPluginConsumer(ConsumerProfile profile) {
    return profile == ConsumerProfile.plugin;
  }

  ConsumerProfile _consumerForServerType(String type) {
    switch (type.toLowerCase().trim()) {
      case 'forge':
      case 'mohist':
        return ConsumerProfile.forge;
      case 'fabric':
        return ConsumerProfile.fabric;
      case 'neoforge':
        return ConsumerProfile.neoforge;
      case 'paper':
      case 'purpur':
      case 'folia':
      case 'canvas':
      case 'leaf':
      case 'spigot':
        return ConsumerProfile.plugin;
      default:
        throw _NativeCommandException(
          'Unknown server type for routing: $type',
          2,
        );
    }
  }

  bool _isKnownServerType(String type) {
    switch (type.toLowerCase().trim()) {
      case 'paper':
      case 'purpur':
      case 'folia':
      case 'canvas':
      case 'leaf':
      case 'spigot':
      case 'forge':
      case 'mohist':
      case 'fabric':
      case 'neoforge':
        return true;
      default:
        return false;
    }
  }

  void _ensureConsumerOwnsServerType(
    ConsumerProfile profile,
    String type, {
    required String command,
  }) {
    if (!_isKnownServerType(type)) {
      return;
    }
    final expected = _consumerForServerType(type);
    if (profile == expected) {
      return;
    }
    throw _NativeCommandException(
      'Server type "$type" belongs to the ${expected.shortName} consumer, '
      'but the active consumer is ${profile.shortName}. Use: ./start.sh '
      '--consumer ${expected.shortName} $command ...',
      2,
    );
  }

  /// Runs without a shell on macOS/Linux (one launch per call instead of
  /// two). A missing executable reads as exit 127, as it did via the shell.
  Future<ProcessResult> _runProcess(
    String executable,
    List<String> args,
  ) async {
    final Future<ProcessResult> Function(String, List<String>)? executor =
        _processExecutor;
    if (executor != null) return executor(executable, args);
    final Map<String, String>? environment = executable == 'tmux'
        ? _tmuxEnvironment
        : null;
    try {
      return await Process.run(
        executable,
        args,
        workingDirectory: context.rootDir,
        runInShell: Platform.isWindows,
        environment: environment,
        includeParentEnvironment: environment == null,
      );
    } on ProcessException catch (error) {
      return ProcessResult(0, 127, '', error.message);
    }
  }

  /// For signal handlers, which cannot await. Same server as [_runProcess].
  ProcessResult _runTmuxSync(List<String> args) {
    final Map<String, String>? environment = _tmuxEnvironment;
    try {
      return Process.runSync(
        'tmux',
        args,
        environment: environment,
        includeParentEnvironment: environment == null,
      );
    } on ProcessException catch (error) {
      return ProcessResult(0, 127, '', error.message);
    }
  }

  /// The environment for every tmux call, or null to inherit ours. A TMUX
  /// naming another server (`tmux -L work`) would route the calls there,
  /// away from the default server that hosts the sessions, so it is dropped.
  static final Map<String, String>? _tmuxEnvironment =
      (Platform.environment['TMUX'] ?? '').isEmpty || _insideDefaultTmux()
      ? null
      : (Map<String, String>.of(Platform.environment)..remove('TMUX'));

  /// Whether we run in a pane of the default tmux server, whose socket is
  /// `$TMUX_TMPDIR/tmux-<uid>/default` (TMUX_TMPDIR defaults to /tmp).
  static bool _insideDefaultTmux() {
    final String socket = (Platform.environment['TMUX'] ?? '').split(',').first;
    if (socket.isEmpty ||
        p.basename(socket) != 'default' ||
        !p.basename(p.dirname(socket)).startsWith('tmux-')) {
      return false;
    }
    final String tmpdir = Platform.environment['TMUX_TMPDIR'] ?? '';
    String real(String path) {
      try {
        return Directory(path).resolveSymbolicLinksSync();
      } on FileSystemException {
        return p.normalize(path);
      }
    }

    return real(p.dirname(p.dirname(socket))) ==
        real(tmpdir.isEmpty ? '/tmp' : tmpdir);
  }

  /// Copies a server's folder without holding up the dashboard.
  Future<void> _copyServer(Directory from, Directory to) async {
    await to.create(recursive: true);
    await for (final FileSystemEntity entity in Directory(
      extendedLengthPath(from.path),
    ).list(followLinks: false)) {
      final String path = p.join(to.path, p.basename(entity.path));
      switch (entity) {
        case Directory():
          await _copyServer(entity, Directory(path));
        case File():
          await entity.copy(path);
        case Link():
          _replaceWithSymlink(path, await entity.target());
      }
    }
  }

  void _copyDirectory(Directory src, Directory dst) {
    if (!src.existsSync()) {
      return;
    }
    dst.createSync(recursive: true);

    for (final entity in Directory(
      extendedLengthPath(src.path),
    ).listSync(recursive: false, followLinks: false)) {
      final base = p.basename(entity.path);
      final nextPath = p.join(dst.path, base);

      if (entity is Directory) {
        _copyDirectory(entity, Directory(nextPath));
      } else if (entity is File) {
        File(nextPath).createSync(recursive: true);
        entity.copySync(nextPath);
      } else if (entity is Link) {
        final target = entity.targetSync();
        _replaceWithSymlink(nextPath, target);
      }
    }
  }

  void _replaceWithSymlink(
    String linkPath,
    String targetPath, {
    bool allowWindowsFileCopy = true,
  }) {
    if (_windowsDeleteReparsePointIfPresent(linkPath)) {
      // Removed without traversing its target.
    }
    final type = FileSystemEntity.typeSync(linkPath, followLinks: false);
    switch (type) {
      case FileSystemEntityType.file:
        File(linkPath).deleteSync();
        break;
      case FileSystemEntityType.directory:
        Directory(linkPath).deleteSync(recursive: true);
        break;
      case FileSystemEntityType.link:
        Link(linkPath).deleteSync();
        break;
      case FileSystemEntityType.notFound:
      case FileSystemEntityType.pipe:
      case FileSystemEntityType.unixDomainSock:
        break;
    }

    Directory(p.dirname(linkPath)).createSync(recursive: true);
    final bool forceWindowsFallback =
        Platform.isWindows &&
        Platform.environment['MULTIPLEXOR_FORCE_WINDOWS_LINK_FALLBACK'] == '1';
    if (!forceWindowsFallback) {
      try {
        Link(linkPath).createSync(targetPath, recursive: true);
        return;
      } on FileSystemException {
        if (!Platform.isWindows) {
          rethrow;
        }
      }
    }

    final String absoluteTarget = p.isAbsolute(targetPath)
        ? p.normalize(targetPath)
        : p.normalize(p.join(p.dirname(linkPath), targetPath));
    final FileSystemEntityType targetType = FileSystemEntity.typeSync(
      absoluteTarget,
    );
    if (targetType == FileSystemEntityType.directory) {
      final ProcessResult junction = Process.runSync('cmd.exe', <String>[
        '/d',
        '/c',
        'mklink',
        '/J',
        linkPath,
        absoluteTarget,
      ], runInShell: false);
      if (junction.exitCode == 0) {
        return;
      }
      throw _NativeCommandException(
        'Could not create Windows directory junction $linkPath -> '
        '$absoluteTarget: ${junction.stderr}',
        1,
      );
    }
    if (targetType == FileSystemEntityType.file) {
      final ProcessResult hardLink = Process.runSync('fsutil.exe', <String>[
        'hardlink',
        'create',
        linkPath,
        absoluteTarget,
      ], runInShell: false);
      if (hardLink.exitCode == 0) {
        return;
      }
      if (!allowWindowsFileCopy) {
        throw _NativeCommandException(
          'Could not create Windows hard link $linkPath -> $absoluteTarget: '
          '${hardLink.stderr}',
          1,
        );
      }
      File(absoluteTarget).copySync(linkPath);
      return;
    }
    throw _NativeCommandException(
      'Link target does not exist: $absoluteTarget',
      1,
    );
  }

  void _deletePathEntity(String path, {required bool recursive}) {
    if (_windowsDeleteReparsePointIfPresent(path)) {
      return;
    }
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    switch (type) {
      case FileSystemEntityType.file:
        File(path).deleteSync();
        break;
      case FileSystemEntityType.directory:
        if (recursive) {
          _deleteDirectoryTree(path);
        } else {
          Directory(path).deleteSync(recursive: false);
        }
        break;
      case FileSystemEntityType.link:
        Link(path).deleteSync();
        break;
      case FileSystemEntityType.pipe:
      case FileSystemEntityType.unixDomainSock:
        File(path).deleteSync();
        break;
      case FileSystemEntityType.notFound:
        break;
    }
  }

  void _deleteDirectoryTree(String path) {
    final directory = Directory(extendedLengthPath(path));
    if (!directory.existsSync()) {
      return;
    }

    for (final entity in directory.listSync(
      recursive: false,
      followLinks: false,
    )) {
      _deletePathEntity(entity.path, recursive: true);
    }

    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        directory.deleteSync(recursive: false);
        return;
      } on FileSystemException {
        if (attempt == 3) {
          rethrow;
        }
        sleep(Duration(milliseconds: 75 * attempt));
        for (final entity in directory.listSync(
          recursive: false,
          followLinks: false,
        )) {
          _deletePathEntity(entity.path, recursive: true);
        }
      }
    }
  }

  bool _isLink(String path) {
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.link) {
      return true;
    }
    return Platform.isWindows && _windowsIsReparsePoint(path);
  }

  bool _windowsIsReparsePoint(String path) {
    if (!Platform.isWindows ||
        FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.notFound) {
      return false;
    }
    try {
      final ProcessResult result = Process.runSync('powershell.exe', <String>[
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        r'$item = Get-Item -LiteralPath $args[0] -Force '
            r'-ErrorAction SilentlyContinue; '
            r'if ($null -ne $item -and (($item.Attributes -band '
            r'[IO.FileAttributes]::ReparsePoint) -ne 0)) '
            r'{ exit 0 } else { exit 1 }',
        path,
      ], runInShell: false);
      return result.exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  bool _windowsDeleteReparsePointIfPresent(String path) {
    if (!_windowsIsReparsePoint(path)) {
      return false;
    }
    final FileSystemEntityType followedType = FileSystemEntity.typeSync(path);
    final List<String> command = followedType == FileSystemEntityType.directory
        ? <String>['/d', '/c', 'rmdir', path]
        : <String>['/d', '/c', 'del', '/f', '/q', path];
    final ProcessResult result = Process.runSync(
      'cmd.exe',
      command,
      runInShell: false,
    );
    if (result.exitCode != 0 ||
        FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.notFound) {
      throw _NativeCommandException(
        'Could not remove Windows link $path: ${result.stderr}',
        1,
      );
    }
    return true;
  }

  String? _resolveLinkTargetAbsolute(String linkPath) {
    if (!_isLink(linkPath)) {
      return null;
    }
    final target = Link(linkPath).targetSync();
    return p.isAbsolute(target)
        ? target
        : p.normalize(p.join(p.dirname(linkPath), target));
  }

  bool _looksNumeric(String value) {
    return RegExp(r'^\d+$').hasMatch(value);
  }

  String _shellQuote(String input) {
    final escaped = input.replaceAll("'", "'\\''");
    return "'$escaped'";
  }

  String _selfInvocationCommand({
    required ConsumerProfile profile,
    required List<String> args,
  }) {
    final _SelfInvocation invocation = _selfInvocation(
      profile: profile,
      args: args,
    );
    return <String>[
      invocation.executable,
      ...invocation.arguments,
    ].map(_shellQuote).join(' ');
  }

  _SelfInvocation _selfInvocation({
    required ConsumerProfile profile,
    required List<String> args,
  }) {
    final String executable = Platform.resolvedExecutable;
    final String base = p.basename(executable).toLowerCase();
    final List<String> arguments = <String>[];
    if (base == 'dart' || base == 'dart.exe' || base.startsWith('dart')) {
      arguments.add('run');
      final String workspaceScript = p.join(
        context.rootDir,
        'MultiplexorApp',
        'bin',
        'main.dart',
      );
      final String runningScript = Platform.script.scheme == 'file'
          ? Platform.script.toFilePath()
          : '';
      arguments.add(
        p.basename(runningScript).toLowerCase() == 'main.dart'
            ? runningScript
            : workspaceScript,
      );
    }
    arguments.addAll(<String>[
      '--root',
      context.rootDir,
      '--consumer',
      profile.shortName,
      ...args,
    ]);
    return _SelfInvocation(executable: executable, arguments: arguments);
  }

  String _windowsBatchQuote(String value) {
    return '"${value.replaceAll('%', '%%').replaceAll('"', '""')}"';
  }

  String _requireValue(List<String> args, String usage) {
    if (args.isEmpty || args.first.trim().isEmpty) {
      throw _NativeCommandException(usage, 2);
    }
    return args.first.trim();
  }

  ConsumerProfile get _activeConsumer {
    return _consumerOverride ??
        context.requestedConsumer ??
        consumerService.readActive();
  }

  String _consumerRoot(ConsumerProfile profile) {
    consumerService.ensureConsumerDirs(profile);
    return consumerService.rootFor(profile);
  }

  String _buildDir(ConsumerProfile profile, String type) {
    return p.join(_consumerRoot(profile), 'builds', type);
  }

  String _instancesDir(ConsumerProfile profile) {
    final legacyDir = p.join(_consumerRoot(profile), 'instances');
    if (!_shouldUseExternalInstanceStore(profile)) {
      return legacyDir;
    }

    final externalDir = p.join(
      _externalInstanceStoreRoot(),
      'instance-store',
      _stablePathHash(context.rootDir),
      profile.shortName,
    );
    Directory(externalDir).createSync(recursive: true);
    _migrateLegacyInstancesDirectory(legacyDir, externalDir);
    return externalDir;
  }

  String _stateDir(ConsumerProfile profile) {
    return p.join(_consumerRoot(profile), 'state');
  }

  String _runtimeDir(ConsumerProfile profile) {
    return p.join(_stateDir(profile), 'runtime');
  }

  String _irisSharedPacksDir(ConsumerProfile profile) {
    return p.join(
      _consumerRoot(profile),
      'shared-plugin-data',
      'iris',
      'packs',
    );
  }

  String _dropinsSource(ConsumerProfile profile, {required bool mods}) {
    final name = mods || !_isPluginConsumer(profile) ? 'mods' : 'plugins';
    final path = p.join(_consumerRoot(profile), 'dropins', name);
    Directory(path).createSync(recursive: true);
    return path;
  }

  String _instanceDir(ConsumerProfile profile, String name) {
    return p.join(_instancesDir(profile), name);
  }

  String _instanceServerProperties(ConsumerProfile profile, String instance) {
    return p.join(_instanceDir(profile, instance), 'server.properties');
  }

  String _activeInstanceFile(ConsumerProfile profile) {
    return p.join(_stateDir(profile), 'active-instance.txt');
  }

  String _activeInstanceLink(ConsumerProfile profile) {
    return p.join(_consumerRoot(profile), 'active-instance');
  }

  String _rootActiveInstanceLink() {
    return p.join(context.rootDir, 'active-instance');
  }

  String _runtimeServerPidFile(ConsumerProfile profile, String instance) {
    return p.join(_runtimeDir(profile), '$instance.server.pid');
  }

  String _runtimeHostPidFile(ConsumerProfile profile, String instance) {
    return p.join(_runtimeDir(profile), '$instance.host.pid');
  }

  String _runtimeHostTokenFile(ConsumerProfile profile, String instance) {
    return p.join(_runtimeDir(profile), '$instance.host.token');
  }

  String _runtimeHostOwnerFile(ConsumerProfile profile, String instance) {
    return p.join(_runtimeDir(profile), '$instance.host.owner');
  }

  String _runtimeLogFile(ConsumerProfile profile, String instance) {
    return p.join(_runtimeDir(profile), '$instance.log');
  }

  String _runtimeRestartLogFile(ConsumerProfile profile, String instance) {
    return p.join(_runtimeDir(profile), '$instance.restart.log');
  }

  String _runtimeRestartPendingFile(ConsumerProfile profile, String instance) {
    return p.join(_runtimeDir(profile), '$instance.restart-pending');
  }

  String _runtimeRestartCancelledFile(
    ConsumerProfile profile,
    String instance,
  ) => p.join(_runtimeDir(profile), '$instance.restart-cancelled');

  String _runtimeRestartTokenFile(ConsumerProfile profile, String instance) {
    return p.join(_runtimeDir(profile), '$instance.restart.token');
  }

  String _pluginsWatchPidFile(ConsumerProfile profile, {required bool mods}) {
    return p.join(
      _stateDir(profile),
      mods ? 'mods-watch.pid' : 'plugins-watch.pid',
    );
  }

  String _pluginsWatchLogFile(ConsumerProfile profile, {required bool mods}) {
    return p.join(
      _stateDir(profile),
      mods ? 'mods-watch.log' : 'plugins-watch.log',
    );
  }

  String _pluginsWatchTokenFile(ConsumerProfile profile, {required bool mods}) {
    return p.join(
      _stateDir(profile),
      mods ? 'mods-watch.token' : 'plugins-watch.token',
    );
  }

  String _pluginsWatchOwnerFile(ConsumerProfile profile, {required bool mods}) {
    return p.join(
      _stateDir(profile),
      mods ? 'mods-watch.owner' : 'plugins-watch.owner',
    );
  }

  int? _readPid(String filePath) {
    final File file = File(filePath);
    final String raw;
    try {
      raw = file.readAsStringSync().trim();
    } on FileSystemException {
      return null;
    }
    final int? pid = int.tryParse(raw);
    if (pid == null || pid <= 0) {
      // Empty means the launcher is between truncate and write; keep it.
      if (raw.isNotEmpty) file.deleteSyncSafe();
      return null;
    }
    return pid;
  }

  /// Replaces [file] through a temp file and rename, so a crash or a
  /// concurrent reader never sees a half-written config. A symlinked file
  /// (shared config) is updated at its target and stays a link.
  void _writeTextAtomic(File file, String content) {
    String target = file.path;
    try {
      if (FileSystemEntity.isLinkSync(target)) {
        target = file.resolveSymbolicLinksSync();
      }
    } on FileSystemException {
      // A dangling link is replaced like a missing file.
    }
    final File temporary = File('$target.$pid.tmp');
    try {
      temporary.parent.createSync(recursive: true);
      temporary.writeAsStringSync(content, flush: true);
      temporary.renameSync(target);
    } finally {
      temporary.deleteSyncSafe();
    }
  }

  List<String> _sharedConfigFilesForInstance(
    ConsumerProfile profile,
    String instance,
  ) {
    final fileNames = <String>{..._sharedConfigFilesBase};
    final dir = Directory(_instanceDir(profile, instance));

    if (dir.existsSync()) {
      for (final entity in dir.listSync(recursive: false, followLinks: false)) {
        if (entity is! File) {
          continue;
        }
        final name = p.basename(entity.path);
        if (name.endsWith('.yml') || name.endsWith('.yaml')) {
          fileNames.add(name);
        }
      }
    }

    return fileNames.toList(growable: false)..sort();
  }

  static const List<String> _allBuildTypes = <String>[
    'paper',
    'purpur',
    'spigot',
    'folia',
    'canvas',
    'leaf',
    'forge',
    'mohist',
    'fabric',
    'neoforge',
  ];

  static const Map<String, String> _runtimeSettingsPresets = <String, String>{
    'aikar':
        '-XX:+UseG1GC -XX:+ParallelRefProcEnabled -XX:MaxGCPauseMillis=200 '
        '-XX:+DisableExplicitGC -XX:+AlwaysPreTouch -XX:G1HeapRegionSize=8M '
        '-XX:G1ReservePercent=20 -XX:InitiatingHeapOccupancyPercent=15 '
        '-XX:+UseStringDeduplication -Dfile.encoding=UTF-8',
    'vanilla': '-Dfile.encoding=UTF-8',
    'conservative':
        '-XX:+UseG1GC -XX:+ParallelRefProcEnabled -XX:MaxGCPauseMillis=300 '
        '-XX:+DisableExplicitGC -XX:+UseStringDeduplication -Dfile.encoding=UTF-8',
  };

  static const List<String> _sharedConfigFilesBase = <String>[
    'banned-ips.json',
    'banned-players.json',
    'whitelist.json',
    'bukkit.yml',
    'commands.yml',
    'help.yml',
    'permissions.yml',
    'purpur.yml',
    'spigot.yml',
    'eula.txt',
  ];

  static const List<String> _sharedConfigDirsBase = <String>['config'];
}

class _DoctorCheck {
  const _DoctorCheck({
    required this.level,
    required this.name,
    required this.detail,
    required this.fixable,
  });

  final String level;
  final String name;
  final String detail;
  final bool fixable;
}

class _FlexibleArgs {
  const _FlexibleArgs({
    required this.options,
    required this.flags,
    required this.positionals,
  });

  final Map<String, String> options;
  final Map<String, bool> flags;
  final List<String> positionals;

  String? option(String name) => options[name];

  bool flag(String name) => flags[name] == true;
}

class _BackupEntry {
  const _BackupEntry({
    required this.profile,
    required this.instance,
    required this.id,
    required this.path,
  });

  final ConsumerProfile profile;
  final String instance;
  final String id;
  final String path;

  Map<String, dynamic> get manifest {
    final file = File(p.join(path, 'manifest.json'));
    if (!file.existsSync()) {
      throw _NativeCommandException(
        'Backup manifest is missing: ${file.path}',
        1,
      );
    }
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is Map<String, dynamic>) {
      return decoded;
    }
    if (decoded is Map) {
      return Map<String, dynamic>.from(decoded);
    }
    throw _NativeCommandException('Invalid backup manifest: ${file.path}', 1);
  }
}

typedef _TmuxSession = ({bool live, DateTime? created});

/// One `tmux list-panes -a` result. [takenAt] is when the query was issued:
/// files written after it cannot be judged by this snapshot. [error] is set
/// when tmux failed for a reason other than having no server, so an empty
/// [sessions] proves nothing.
class _TmuxSnapshot {
  _TmuxSnapshot(this.takenAt, this.sessions, {this.error});

  final DateTime takenAt;
  final Map<String, _TmuxSession> sessions;
  final String? error;
}

class _NoServerBuild extends _NativeCommandException {
  _NoServerBuild(String message) : super(message, 1);
}

class _ServerDownload {
  const _ServerDownload(
    this.name,
    this.url,
    this.description, {
    this.sha256,
    this.recent = const [],
  });
  final String name, url, description;
  final String? sha256;
  final List<String> recent;
}

bool _isBuildLabel(String value) => RegExp(r'^#?[\w.-]+$').hasMatch(value);

List<String> _recentBuildNumbers(Iterable<dynamic> builds) {
  final ids =
      builds
          .map((id) => int.tryParse('$id'))
          .whereType<int>()
          .where((id) => id > 0)
          .toSet()
          .toList()
        ..sort((a, b) => b.compareTo(a));
  return ids.take(6).map((id) => '#$id').toList();
}

class _NativeCommandException implements Exception {
  _NativeCommandException(this.message, this.exitCode);

  final String message;
  final int exitCode;

  @override
  String toString() => message;
}

enum _LaunchKind { jar, argsFile }

class _SelfInvocation {
  const _SelfInvocation({required this.executable, required this.arguments});

  final String executable;
  final List<String> arguments;
}

class _LaunchTarget {
  _LaunchTarget({required this.kind, required this.path});

  final _LaunchKind kind;
  final String path;
}

class _RuntimeSettingsData {
  const _RuntimeSettingsData({
    this.heap = '4G',
    this.javaExecutable = 'java',
    this.jvmArgs =
        '-XX:+UseG1GC -XX:+ParallelRefProcEnabled -XX:MaxGCPauseMillis=200 '
        '-XX:+DisableExplicitGC -XX:+AlwaysPreTouch -XX:G1HeapRegionSize=8M '
        '-XX:G1ReservePercent=20 -XX:InitiatingHeapOccupancyPercent=15 '
        '-XX:+UseStringDeduplication -Dfile.encoding=UTF-8',
    this.profile = 'aikar',
    this.noLineWrap = true,
    this.consoleLogFormat = 'minimal',
  });

  static const _RuntimeSettingsData defaults = _RuntimeSettingsData();

  final String heap;
  final String javaExecutable;
  final String jvmArgs;
  final String profile;

  /// When true, the tmux launch script disables DECAWM so long server lines
  /// clip at the pane edge instead of wrapping. The log file is unaffected.
  final bool noLineWrap;

  /// 'minimal' strips the [time level]: prefix from the console only.
  /// 'default' uses the server's bundled log4j2 config.
  final String consoleLogFormat;

  _RuntimeSettingsData copyWith({
    String? heap,
    String? javaExecutable,
    String? jvmArgs,
    String? profile,
    bool? noLineWrap,
    String? consoleLogFormat,
  }) {
    return _RuntimeSettingsData(
      heap: heap ?? this.heap,
      javaExecutable: javaExecutable ?? this.javaExecutable,
      jvmArgs: jvmArgs ?? this.jvmArgs,
      profile: profile ?? this.profile,
      noLineWrap: noLineWrap ?? this.noLineWrap,
      consoleLogFormat: consoleLogFormat ?? this.consoleLogFormat,
    );
  }
}

class _RuntimeTargetArgs {
  const _RuntimeTargetArgs({required this.instance, required this.noConsole});

  final String? instance;
  final bool noConsole;
}

class _ServerCreateArguments {
  const _ServerCreateArguments({
    required this.options,
    required this.artifacts,
  });

  final Map<String, String> options;
  final List<String> artifacts;
}

class _DropinSyncReport {
  const _DropinSyncReport({
    required this.copiedJars,
    required this.preservedJars,
    required this.failedJars,
  });

  final List<String> copiedJars;
  final List<String> preservedJars;
  final List<String> failedJars;
}

class _FolderOpener {
  const _FolderOpener(this.executable, {this.prefixArgs = const <String>[]});

  final String executable;
  final List<String> prefixArgs;
}

class _Version implements Comparable<_Version> {
  _Version({required this.major, required this.minor, required this.patch});

  final int major;
  final int minor;
  final int patch;

  factory _Version.parse(String value) {
    final parts = value.split('.').map(int.tryParse).toList(growable: false);
    return _Version(
      major: parts.isNotEmpty && parts[0] != null ? parts[0]! : 0,
      minor: parts.length > 1 && parts[1] != null ? parts[1]! : 0,
      patch: parts.length > 2 && parts[2] != null ? parts[2]! : 0,
    );
  }

  @override
  int compareTo(_Version other) {
    if (major != other.major) {
      return major.compareTo(other.major);
    }
    if (minor != other.minor) {
      return minor.compareTo(other.minor);
    }
    return patch.compareTo(other.patch);
  }
}

extension on File {
  void deleteSyncSafe() {
    if (existsSync()) {
      deleteSync();
    }
  }
}
