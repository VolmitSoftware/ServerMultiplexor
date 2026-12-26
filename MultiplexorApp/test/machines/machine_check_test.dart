import 'dart:io';

import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/machines/machine_check.dart';
import 'package:multiplexor/services/machines/machine_connection.dart';
import 'package:multiplexor/services/machines/machine_links.dart';
import 'package:multiplexor/services/machines/machine_protocol.dart';
import 'package:multiplexor/services/machines/machine_server.dart';
import 'package:multiplexor/services/machines/machine_ssh.dart';
import 'package:multiplexor/services/machines/machine_store.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/passthrough_service.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/machine_pipe.dart';

void main() {
  late Directory root;
  late Map<String, Object?> tools;
  late MachineLinks links;
  String? offline;

  /// The levels and texts of the check, without the address line.
  Future<List<String>> check() async => <String>[
    for (final MachineCheck check in await checkMachine(links, testMachine()))
      '${check.level.name}: ${check.text}',
  ];

  void server(int port) =>
      File(
          p.join(
            root.path,
            'consumers',
            'plugin-consumers',
            'instances',
            'lobby',
            'server.properties',
          ),
        )
        ..createSync(recursive: true)
        ..writeAsStringSync('server-port=$port\n');

  setUp(() {
    root = Directory.systemTemp.createTempSync('machine-check-');
    addTearDown(() => root.deleteSync(recursive: true));
    tools = <String, Object?>{
      'java': 25,
      'tmux': true,
      'free': 80 * 1024 * 1024 * 1024,
    };
    offline = null;
    final ManagerContext context = ManagerContext(
      rootDir: p.join(root.path),
      verbose: false,
    );
    final ConsumerService consumers = ConsumerService(context);
    final bool windows = Platform.isWindows;
    final File ssh = File(p.join(root.path, windows ? 'ssh.bat' : 'ssh'))
      ..writeAsStringSync(
        '${windows ? '@' : '#!/bin/sh\n'}echo hostname 127.0.0.1\n',
      );
    if (!windows) Process.runSync('chmod', <String>['+x', ssh.path]);
    final MachineStore store = MachineStore(p.join(root.path, 'here'))
      ..save(testMachine());
    links = MachineLinks(
      store,
      ssh: MachineSsh(store.knownHosts, program: ssh.path),
      open: (Machine machine) async {
        if (offline case final String reason) throw MachineOffline(reason);
        return MachinePipe(
          MachineServer(
            consumers: consumers,
            commandsFor: (profile) =>
                PassthroughService(context, consumers)
                  ..setConsumerOverride(profile),
            handlers: <String, MachineHandler>{
              'tools': (MachineFrame request) async => MachineFrame(tools),
            },
          ),
        );
      },
    );
    addTearDown(links.close);
  });

  test('a ready machine passes', () async {
    expect(await check(), <String>[
      'pass: Connected to me@pc (Linux x64, /srv/multiplexor)',
      'pass: Multiplexor ${links.version}',
      'pass: Java 25',
      'pass: tmux',
      'pass: 80.0 GiB of disk free',
    ]);
  });

  test('missing programs fail, old Java and a full disk warn', () async {
    tools = <String, Object?>{
      'java': null,
      'tmux': false,
      'free': 1024 * 1024 * 1024,
    };
    expect(
      await check(),
      containsAll(<String>[
        'fail: Java is missing',
        'fail: tmux is missing',
        'warn: 1.0 GiB of disk free',
      ]),
    );
    tools = <String, Object?>{'java': 21, 'tmux': true, 'free': null};
    expect(await check(), contains('warn: Java 21'));
  });

  test('an unreachable machine reports only that', () async {
    offline = 'connect to host pc port 22: Connection refused';
    expect(await check(), <String>[
      'fail: connect to host pc port 22: Connection refused',
    ]);
  });

  test('RCON that answers here is a warning', () async {
    final ServerSocket rcon = await ServerSocket.bind('127.0.0.1', 0);
    server(rcon.port - 10000);
    expect(
      await check(),
      contains(
        'warn: RCON can be reached from this computer: '
        'plugin/lobby (${rcon.port})',
      ),
    );
    await rcon.close();
    expect(
      await check(),
      contains('pass: RCON cannot be reached from this computer'),
    );
  });

  test('RCON that drops the connection is no failure of the check', () async {
    server(25565);
    final List<String> checks = await IOOverrides.runZoned(
      check,
      // Dart reports a reset during connect without a SocketException.
      socketConnect:
          (
            Object? host,
            int port, {
            Object? sourceAddress,
            int sourcePort = 0,
            Duration? timeout,
          }) async => throw const OSError('Connection reset by peer', 54),
    );
    expect(checks, contains('pass: RCON cannot be reached from this computer'));
  });
}
