part of 'native_command_service.dart';

/// Both ends of a server copy between machines. Failures are [StateError]s.
extension NativeServerCopy on NativeCommandService {
  /// The settings a copy of the stopped server [instance] needs, and its
  /// folder.
  Future<
    ({
      Directory folder,
      Map<String, String> source,
      Map<String, String> settings,
    })
  >
  copyableServer(ConsumerProfile profile, String instance) =>
      _forCopy(() async {
        final String name = _validateSimpleName(instance, label: 'instance');
        if (!_instanceExists(profile, name)) {
          throw _NativeCommandException('Instance not found: $name', 2);
        }
        _ensureNetworkDetached(profile, name, action: 'copying it');
        _ensureGameInstance(profile, name, 'copy');
        if (await _recoveryIsRunning(profile, name) ||
            _runtimeRestartPending(profile, name)) {
          throw _NativeCommandException('Stop $name before copying it.', 2);
        }
        final _RuntimeSettingsData settings = _runtimeSettingsLoad(
          profile,
          instance: name,
          includeEnvironment: false,
        );
        return (
          folder: serverFolder(profile, name),
          source: <String, String>{
            for (final MapEntry<String, String> field in _serverSource(
              profile,
              name,
            ).entries)
              if (!_fieldsOfOneMachine.contains(field.key))
                field.key: field.value,
          },
          settings: <String, String>{
            'HEAP_SIZE': settings.heap,
            'JVM_ARGS': settings.jvmArgs,
            'NO_LINE_WRAP': '${settings.noLineWrap}',
            'CONSOLE_LOG_FORMAT': settings.consoleLogFormat,
          },
        );
      });

  Directory serverFolder(ConsumerProfile profile, String name) =>
      Directory(_instanceDir(profile, name));

  static const Set<String> _fieldsOfOneMachine = <String>{
    'jar',
    'jar_rel',
    'installer',
    'args_file_rel',
    'isolated',
    'locked',
    'pin_salt',
    'pin_hash',
    'copy',
    'arriving',
  };

  /// Where the files of the future server [name] gather, on the disk that
  /// holds the servers.
  Directory incomingServer(ConsumerProfile profile, String name) =>
      Directory(p.join('${_instancesDir(profile)}.incoming', name));

  Future<void> checkCopyName(ConsumerProfile profile, String name) =>
      _forCopy(() async => _ensureCopyNameFree(profile, name));

  void _ensureCopyNameFree(ConsumerProfile profile, String name) {
    _validateSimpleName(name, label: 'instance');
    if (FileSystemEntity.typeSync(
          _instanceDir(profile, name),
          followLinks: false,
        ) !=
        FileSystemEntityType.notFound) {
      throw _NativeCommandException('A server named $name exists already.', 2);
    }
    _ensureSessionNameFree(profile, name);
  }

  /// Whether [name] came from the copy [manifest] describes. [installCopy] may
  /// still have to finish it.
  bool isCopyInstalled(
    ConsumerProfile profile,
    String name,
    CopyManifest manifest,
  ) {
    if (!_instanceExists(profile, name)) return false;
    final Map<String, String> source = _serverSource(profile, name);
    return source['copy'] == manifest.id || source['arriving'] == manifest.id;
  }

  /// Turns the complete [files] into the server [name]. After a failure they
  /// are back where they were. [beforeMove] may still stop it.
  Future<CopiedServer> installCopy(
    ConsumerProfile profile,
    String name,
    CopyManifest manifest,
    Directory files, {
    required void Function() beforeMove,
  }) => _forCopy(
    () => _oneInstall(() async {
      final Directory target = Directory(_instanceDir(profile, name));
      if (!isCopyInstalled(profile, name, manifest)) {
        _ensureCopyNameFree(profile, name);
        // The marker goes first: a repeated request must find it.
        _writeServerSource(
          files.path,
          fields: <String, String>{
            ...manifest.source,
            'isolated': 'true',
            'arriving': manifest.id,
          },
        );
        beforeMove();
        files.renameSync(target.path);
        try {
          await _adoptCopy(profile, name, manifest);
        } catch (_) {
          await target.rename(files.path);
          rethrow;
        }
      } else if (_serverSource(profile, name).containsKey('arriving')) {
        await _adoptCopy(profile, name, manifest);
      }
      String? warning;
      try {
        await _runtimeJavaPreflight(profile, name);
      } on _NativeCommandException catch (error) {
        warning = error.message;
      } on StateError catch (error) {
        warning = error.message;
      }
      return (
        name: name,
        port: _instanceGetServerPort(profile, name),
        warning: warning,
      );
    }),
  );

  static final AsyncGate _installs = AsyncGate();

  /// A session that lost its connection may still be installing the same copy.
  Future<T> _oneInstall<T>(Future<T> Function() operation) =>
      _installs.run(() async {
        final File file = File(
          p.join(context.globalStateDir, 'copy-install.lock'),
        );
        await file.parent.create(recursive: true);
        final RandomAccessFile lock = await file.open(mode: FileMode.append);
        try {
          await lock.lock(FileLock.blockingExclusive);
          return await _withNetworkRuntimeStart(operation);
        } finally {
          await lock.close();
        }
      });

  /// Fits a copied server to this machine. Running it again after it was cut
  /// short gives the same result.
  Future<void> _adoptCopy(
    ConsumerProfile profile,
    String name,
    CopyManifest manifest,
  ) async {
    final String folder = _instanceDir(profile, name);
    final String jar = p.join(folder, 'server.jar');
    final Map<String, String> source = Map<String, String>.of(
      _serverSource(profile, name),
    );
    if (source['launch'] == 'argsfile') {
      source['args_file_rel'] =
          _findInstalledServerArgsFile(folder) ??
          (throw _NativeCommandException(
            '${manifest.server} has no start files for this system.',
            2,
          ));
    } else if (File(jar).existsSync()) {
      final String managed = await _importManagedLaunchJar(profile, jar);
      _replaceWithSymlink(jar, managed);
      source['jar'] = managed;
    }
    _writeServerSource(folder, fields: source);
    File(_runtimeSettingsFile(profile, instance: name)).writeAsStringSync(
      <String>[
        for (final MapEntry<String, String> setting
            in manifest.settings.entries)
          '${setting.key}=${setting.value}\n',
      ].join(),
    );
    final int port = _instanceGetServerPort(profile, name);
    if (configuredInstancePorts()[port]!.length > 1 ||
        await _runtimeSocketPortInUse(port)) {
      _instanceMovePorts(
        profile,
        name,
        await _findAvailableServerPort(profile, name),
      );
    }
    _instanceRenameStyledMotd(profile, manifest.server, name);
    _instanceEnsureRestartScript(profile, name);
    _writeServerSource(
      folder,
      fields: <String, String>{
        for (final MapEntry<String, String> field in source.entries)
          if (field.key != 'arriving') field.key: field.value,
        'copy': manifest.id,
      },
    );
  }

  static Future<T> _forCopy<T>(Future<T> Function() operation) async {
    try {
      return await operation();
    } on _NativeCommandException catch (error) {
      throw StateError(error.message);
    }
  }
}
