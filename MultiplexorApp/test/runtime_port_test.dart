import 'dart:io';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/native_command_service.dart';
import 'package:multiplexor/utils/process_runner.dart';
import 'package:path/path.dart' as p;
import 'package:multiplexor/services/networks/network_configuration.dart';
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

void main() {
  late Directory root;
  late NativeCommandService service;
  late String instanceDirectory;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('multiplexor-ports-');
    final ManagerContext context = ManagerContext(
      rootDir: root.path,
      verbose: false,
    );
    final ConsumerService consumers = ConsumerService(context);
    instanceDirectory = p.join(
      consumers.rootFor(ConsumerProfile.plugin),
      'instances',
      'port-test',
    );
    service = NativeCommandService(
      context: context,
      consumerService: consumers,
      javaInspector: (String _) async => 25,
      processExecutor: (String executable, List<String> arguments) async =>
          executable == 'tmux' && arguments.first == '-V'
          ? ProcessResult(0, 0, '', '')
          : ProcessResult(
              0,
              1,
              '',
              executable == 'tmux'
                  ? 'no server running on /tmp/tmux-0/default\n'
                  : '',
            ),
    );
    final CapturedResult created = await service.execute(<String>[
      'instance',
      'create',
      'port-test',
      '--isolated',
    ], stream: false);
    expect(created.exitCode, 0, reason: created.stderr);
  });

  tearDown(() {
    service.disposeRcon();
    root.deleteSync(recursive: true);
  });

  Future<int> preparePort(int configured) async {
    final CapturedResult configuredResult = await service.execute(<String>[
      'instance',
      'port',
      'port-test',
      '$configured',
    ], stream: false);
    expect(configuredResult.exitCode, 0, reason: configuredResult.stderr);
    final CapturedResult started = await service
        .execute(<String>['runtime', 'start', 'port-test'], stream: false)
        .timeout(const Duration(seconds: 5));
    expect(started.exitCode, 2);
    expect(started.stderr, contains('No launch target found'));
    return int.parse(
      File(p.join(instanceDirectory, 'server.properties'))
          .readAsLinesSync()
          .firstWhere((String line) => line.startsWith('server-port='))
          .split('=')
          .last,
    );
  }

  test('runtime preserves an available configured port', () async {
    const int configured = 30000;
    final int assigned = await IOOverrides.runWithIOOverrides(
      () => preparePort(configured),
      _PortBindOverrides(freePort: configured),
    );
    expect(assigned, configured);
  });

  for (final InternetAddress address in <InternetAddress>[
    InternetAddress.anyIPv4,
    InternetAddress.anyIPv6,
  ]) {
    test('runtime skips a port held on ${address.address}', () async {
      final ServerSocket socket;
      try {
        socket = await ServerSocket.bind(address, 0);
      } on SocketException catch (error) {
        if (address.type == InternetAddressType.IPv6 &&
            const <int>{
              47,
              49,
              97,
              99,
              10047,
              10049,
            }.contains(error.osError?.errorCode)) {
          markTestSkipped('IPv6 is unavailable');
          return;
        }
        rethrow;
      }
      addTearDown(socket.close);
      expect(await preparePort(socket.port), isNot(socket.port));
    });
  }

  for (final int errorCode in <int>[48, 10048]) {
    test(
      'runtime rejects address-in-use error $errorCode during fallback',
      () async {
        final int assigned = await IOOverrides.runWithIOOverrides(
          () => preparePort(25565),
          _PortBindOverrides(blockedPort: 25565, blockedErrorCode: errorCode),
        );
        expect(assigned, isNot(25565));
      },
    );
  }

  test(
    'port edits replace server.properties instead of rewriting it',
    () async {
      final String properties = p.join(instanceDirectory, 'server.properties');
      // A hard link shares the inode: an in-place write would change it too.
      final String previous = p.join(root.path, 'previous.properties');
      final ProcessResult linked = await Process.run('ln', <String>[
        '-f',
        properties,
        previous,
      ]);
      expect(linked.exitCode, 0, reason: '${linked.stderr}');
      final String before = File(previous).readAsStringSync();

      final CapturedResult result = await service.execute(<String>[
        'instance',
        'port',
        'port-test',
        '30123',
      ], stream: false);
      expect(result.exitCode, 0, reason: result.stderr);
      expect(
        File(properties).readAsStringSync(),
        contains('server-port=30123'),
      );
      expect(File(previous).readAsStringSync(), before);
    },
    skip: Platform.isWindows ? 'Uses ln for a hard link' : false,
  );

  test('a shared spigot.yml link survives the restart-script update', () async {
    final File shared = File(p.join(root.path, 'shared-spigot.yml'))
      ..writeAsStringSync('settings:\n  restart-script: ./start.sh\n');
    final String spigot = p.join(instanceDirectory, 'spigot.yml');
    if (File(spigot).existsSync()) File(spigot).deleteSync();
    Link(spigot).createSync(shared.path);

    await service.execute(<String>[
      'runtime',
      'start',
      'port-test',
    ], stream: false);

    expect(FileSystemEntity.isLinkSync(spigot), isTrue);
    expect(shared.readAsStringSync(), contains('multiplexor-restart'));
  }, skip: Platform.isWindows ? 'Symlinks need privileges' : false);

  group('spigot.yml network and restart-script writes', () {
    late File spigot;

    setUp(() {
      spigot = File(p.join(instanceDirectory, 'spigot.yml'));
    });

    void joinNetwork() {
      final NetworkConfigDocument document = NetworkConfigDocument(
        NetworkConfigFormat.yaml,
        spigot.existsSync() ? spigot.readAsStringSync() : '',
      )..set('settings.bungeecord', false);
      spigot.writeAsStringSync(document.render());
    }

    Future<void> writeRestartScript() async {
      await service.execute(<String>[
        'runtime',
        'start',
        'port-test',
      ], stream: false);
    }

    Map<Object?, Object?> settings() {
      final String text = spigot.readAsStringSync();
      expect(text, isNot(startsWith('{')), reason: text);
      final Object? document = loadYaml(text);
      expect(document, isA<Map<Object?, Object?>>(), reason: text);
      final Object? value = (document as Map<Object?, Object?>)['settings'];
      expect(value, isA<Map<Object?, Object?>>(), reason: text);
      return value as Map<Object?, Object?>;
    }

    void expectBothKeys(Map<Object?, Object?> values) {
      expect(values['bungeecord'], isFalse);
      expect(values['restart-script'], contains('multiplexor-restart'));
    }

    test('joining a network on a new file, then restart-script', () async {
      if (spigot.existsSync()) spigot.deleteSync();
      joinNetwork();
      await writeRestartScript();
      expectBothKeys(settings());
    });

    test('restart-script on a new file, then joining a network', () async {
      if (spigot.existsSync()) spigot.deleteSync();
      await writeRestartScript();
      joinNetwork();
      expectBothKeys(settings());
    });

    for (final bool networkFirst in <bool>[true, false]) {
      test(
        'existing block file keeps other keys, network first: $networkFirst',
        () async {
          spigot.writeAsStringSync(
            '# Spigot settings\n'
            'config-version: 12\n'
            'messages:\n'
            '  whitelist: Not allowed\n',
          );
          if (networkFirst) {
            joinNetwork();
            await writeRestartScript();
          } else {
            await writeRestartScript();
            joinNetwork();
          }
          final String text = spigot.readAsStringSync();
          expect(text, startsWith('# Spigot settings\n'));
          final Map<Object?, Object?> document =
              loadYaml(text) as Map<Object?, Object?>;
          expect(document['config-version'], 12);
          expect(document['messages'], <String, Object?>{
            'whitelist': 'Not allowed',
          });
          expectBothKeys(settings());
        },
      );
    }
  });

  for (final int errorCode in <int>[47, 49, 10047, 10049]) {
    test('runtime keeps IPv4 usable after IPv6 error $errorCode', () async {
      const int configured = 30000;
      final int assigned = await IOOverrides.runWithIOOverrides(
        () => preparePort(configured),
        _PortBindOverrides(freePort: configured, ipv6ErrorCode: errorCode),
      );
      expect(assigned, configured);
    });
  }
}

final class _PortBindOverrides extends IOOverrides {
  _PortBindOverrides({
    this.blockedPort,
    this.blockedErrorCode,
    this.ipv6ErrorCode,
    this.freePort,
  });

  final int? blockedPort;
  final int? blockedErrorCode;
  final int? ipv6ErrorCode;
  final int? freePort;

  @override
  Future<ServerSocket> serverSocketBind(
    dynamic address,
    int port, {
    int backlog = 0,
    bool v6Only = false,
    bool shared = false,
  }) {
    if (port == blockedPort) {
      throw SocketException(
        'Failed to create server socket',
        osError: OSError('Socket address is occupied', blockedErrorCode!),
      );
    }
    if (ipv6ErrorCode != null &&
        address is InternetAddress &&
        address.type == InternetAddressType.IPv6) {
      throw SocketException(
        'Failed to create server socket',
        osError: OSError('IPv6 unavailable', ipv6ErrorCode!),
      );
    }
    return super.serverSocketBind(
      address,
      port == freePort ? 0 : port,
      backlog: backlog,
      v6Only: v6Only,
      shared: shared,
    );
  }
}
