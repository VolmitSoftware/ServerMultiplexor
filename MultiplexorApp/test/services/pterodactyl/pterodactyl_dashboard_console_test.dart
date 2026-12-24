import 'dart:async';

import 'package:multiplexor/services/monitor/console_log.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_console_protocol.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_console_session.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_dashboard_console.dart';
import 'package:test/test.dart';

final class _Connection implements PterodactylConsoleConnection {
  final StreamController<PterodactylConsoleEvent> _events =
      StreamController<PterodactylConsoleEvent>();
  bool connected = false;
  bool closed = false;

  void send(PterodactylConsoleEvent event) => _events.add(event);

  @override
  Stream<PterodactylConsoleEvent> get events => _events.stream;

  @override
  Future<void> get done => _events.done;

  @override
  Future<void> connect() async => connected = true;

  @override
  Future<void> close() async => closed = true;

  @override
  Future<void> requestLogs() async {}

  @override
  Future<void> requestStats() async {}

  @override
  Future<void> sendCommand(String command) async {}
}

void main() {
  late List<_Connection> connections;
  PterodactylDashboardConsole console({Duration settle = Duration.zero}) =>
      PterodactylDashboardConsole(() async {
        final _Connection connection = _Connection();
        connections.add(connection);
        return connection;
      }, settleTime: settle);
  List<String> lines(PterodactylDashboardConsole console) => <String>[
    for (final ConsoleLine line in console.view.console.lines) line.plain,
  ];
  setUp(() => connections = <_Connection>[]);

  test('passing over a server opens no connection', () async {
    final PterodactylDashboardConsole server = console(
      settle: const Duration(minutes: 1),
    );
    expect(await server.poll(), isFalse);
    server.rest();
    await pumpEventQueue();
    expect(connections, isEmpty);
  });

  test('shows output, sent commands and panel errors as lines', () async {
    final PterodactylDashboardConsole server = console();
    await server.poll();
    await pumpEventQueue();
    expect(server.message, 'Connecting');
    expect(connections.single.connected, isTrue);

    connections.single
      ..send(
        const PterodactylConsoleConnectionEvent(
          PterodactylConsoleConnectionState.connected,
        ),
      )
      ..send(const PterodactylConsoleOutput(<String>['Done', 'Ready']))
      ..send(
        const PterodactylConsoleDaemonMessage('Out of disk', isError: true),
      );
    await pumpEventQueue();
    server.echo('list');

    expect(server.message, isNull);
    expect(await server.poll(), isTrue);
    expect(await server.poll(), isFalse);
    expect(lines(server), <String>[
      'Done',
      'Ready',
      '[ERROR] Out of disk',
      '> list',
    ]);
    expect(server.view.console.lines[2].level, ConsoleLevel.error);
    expect(connections, hasLength(1));
  });

  test('leaving closes the connection and coming back opens one', () async {
    final PterodactylDashboardConsole server = console();
    await server.poll();
    await pumpEventQueue();
    connections.single.send(const PterodactylConsoleOutput(<String>['Old']));
    await pumpEventQueue();

    server.rest();
    await pumpEventQueue();
    expect(connections.single.closed, isTrue);
    expect(lines(server), <String>['Old']);

    await server.poll();
    await pumpEventQueue();
    expect(connections, hasLength(2));
    connections.last.send(
      const PterodactylConsoleOutput(<String>['Old', 'New']),
    );
    await pumpEventQueue();
    expect(lines(server), <String>['Old', 'New']);
  });

  test('a connection that opens after leaving is closed unused', () async {
    final Completer<PterodactylConsoleConnection> opening =
        Completer<PterodactylConsoleConnection>();
    final PterodactylDashboardConsole server = PterodactylDashboardConsole(
      () => opening.future,
      settleTime: Duration.zero,
    );
    await server.poll();
    server.rest();
    final _Connection late = _Connection();
    opening.complete(late);
    await pumpEventQueue();
    expect(late.closed, isTrue);
    expect(late.connected, isFalse);
  });

  test('an ended or refused connection says why and is not retried', () async {
    final PterodactylDashboardConsole server = console();
    await server.poll();
    await pumpEventQueue();
    connections.single.send(
      const PterodactylConsoleConnectionEvent(
        PterodactylConsoleConnectionState.ended,
        message: 'The server was deleted',
      ),
    );
    await pumpEventQueue();
    await server.poll();
    await server.poll();
    await pumpEventQueue();
    expect(server.message, 'The server was deleted');
    expect(connections, hasLength(1));

    int attempts = 0;
    final PterodactylDashboardConsole refused = PterodactylDashboardConsole(
      () async {
        attempts++;
        throw const PterodactylConsoleUnavailableException('No access');
      },
      settleTime: Duration.zero,
    );
    await refused.poll();
    await pumpEventQueue();
    expect(await refused.poll(), isTrue);
    await refused.poll();
    await pumpEventQueue();
    expect(refused.message, 'No access');
    expect(attempts, 1);
  });
}
