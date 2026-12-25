import 'dart:async';
import 'dart:io';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/machines/machine_connection.dart';
import 'package:multiplexor/services/machines/machine_links.dart';
import 'package:multiplexor/services/machines/machine_server.dart';
import 'package:multiplexor/services/machines/machine_store.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/monitor/fleet_feed.dart';
import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/monitor/workspace_feed.dart';
import 'package:multiplexor/services/runtime_state.dart';
import 'package:multiplexor/services/server_commands.dart';
import 'package:test/test.dart';

import '../support/fake_commands.dart';
import '../support/machine_pipe.dart';

String _row(
  String name, {
  RuntimeState state = RuntimeState.running,
  int port = 25565,
}) => metricsTsvRow(
  name: name,
  state: state,
  locked: false,
  isolated: false,
  port: port,
);

Map<ConsumerProfile, FakeCommands> _workspace() =>
    <ConsumerProfile, FakeCommands>{
      for (final ConsumerProfile profile in ConsumerProfile.values)
        profile: FakeCommands(),
    };

void main() {
  late Directory root;
  late Map<ConsumerProfile, FakeCommands> here;
  late Map<ConsumerProfile, FakeCommands> there;
  late MachineLinks links;
  late MachinePipe pipe;
  late FleetFeed fleet;
  Object? refuse;
  Completer<void>? opening;

  setUp(() {
    root = Directory.systemTemp.createTempSync('fleet-test-');
    final ConsumerService consumers = ConsumerService(
      ManagerContext(rootDir: root.path, verbose: false),
    );
    here = _workspace();
    there = _workspace();
    refuse = null;
    opening = null;
    links = MachineLinks(
      MachineStore(root.path),
      open: (Machine machine) async {
        await opening?.future;
        if (refuse case final Object error) throw error;
        return pipe = MachinePipe(
          MachineServer(
            consumers: consumers,
            commandsFor: (ConsumerProfile profile) => there[profile]!,
          ),
        );
      },
    );
    fleet = FleetFeed(
      local: WorkspaceFeed(<ConsumerProfile, ServerCommands>{...here}),
      links: links,
      trends: Directory('${root.path}/trends'),
    );
    here[ConsumerProfile.plugin]!.answer('runtime metrics', _row('lobby'));
    there[ConsumerProfile.plugin]!
      ..answer(
        'runtime metrics',
        '${_row('lobby', port: 25570)}\n'
            '${_row('mirror', state: RuntimeState.stopped)}',
      )
      ..answer('instance current', 'lobby');
  });
  tearDown(() async {
    await links.close();
    root.deleteSync(recursive: true);
  });

  /// One sweep, with every machine given the time to answer.
  Future<MonitorSnapshot> sweep() async {
    await fleet.sweep();
    await fleet.settle();
    return fleet.snapshot();
  }

  test('without added machines the list is this workspace alone', () async {
    final MonitorSnapshot snapshot = await sweep();

    expect(snapshot.instances, <String>['plugin/lobby']);
    expect(snapshot.machines, isEmpty);
    expect(snapshot.displayNameFor('plugin/lobby'), 'lobby');
  });

  test('servers with the same name stay apart on two machines', () async {
    links.store.save(testMachine());

    final MonitorSnapshot snapshot = await sweep();

    expect(snapshot.instances, <String>[
      'plugin/lobby',
      'pc:plugin/lobby',
      'pc:plugin/mirror',
    ]);
    expect(snapshot.latestFor('plugin/lobby')!.port, 25565);
    expect(snapshot.latestFor('pc:plugin/lobby')!.port, 25570);
    expect(fleet.latest('pc:plugin/lobby')!.port, 25570);
    expect(snapshot.primaryInstances, <String>{'pc:plugin/lobby'});
    expect(snapshot.nameFor('pc:plugin/lobby'), 'lobby');
    expect(snapshot.displayNameFor('pc:plugin/lobby'), 'lobby on PC');
    expect(snapshot.consumerFor('pc:plugin/lobby'), ConsumerProfile.plugin);
    expect(
      <(String, int, int)>[
        for (final MonitorMachine machine in snapshot.machines)
          (machine.id, machine.running, machine.servers),
      ],
      <(String, int, int)>[(localMachine, 1, 1), ('pc', 1, 2)],
    );
    expect(snapshot.operationBlockReasons, isEmpty);
  });

  test('a machine that does not answer holds nothing back', () async {
    links.store.save(testMachine());
    opening = Completer<void>();

    await fleet.sweep().timeout(const Duration(seconds: 5));
    final MonitorSnapshot snapshot = fleet.snapshot();

    expect(snapshot.instances, <String>['plugin/lobby']);
    expect(snapshot.machines.last.status, 'connecting');
    opening!.complete();
  });

  test('a machine that drops out keeps its servers and blocks them', () async {
    links.store.save(testMachine());
    await sweep();
    refuse = StateError('No route to host');
    pipe.cut();
    await pipe.done;
    await pumpEventQueue();

    final MonitorSnapshot snapshot = await sweep();

    expect(snapshot.instances, contains('pc:plugin/lobby'));
    expect(snapshot.reachable('pc:plugin/lobby'), isFalse);
    expect(snapshot.reachable('plugin/lobby'), isTrue);
    expect(snapshot.machines.last.status, 'offline');
    expect(
      snapshot.operationBlockReasonFor('pc:plugin/lobby'),
      'PC is offline',
    );
    expect(snapshot.operationBlockReasonFor('plugin/lobby'), isNull);
  });

  test('a machine that never answered keeps its stored charts', () async {
    links.store.save(testMachine());
    final File trend = File('${root.path}/trends/pc/plugin/lobby.jsonl')
      ..createSync(recursive: true);
    refuse = StateError('No route to host');

    final MonitorSnapshot snapshot = await sweep();
    await fleet.retain(snapshot.instances);

    expect(trend.existsSync(), isTrue);
  });

  test('a removed machine leaves the list and a new one joins it', () async {
    links.store.save(testMachine());
    await sweep();

    links.store.remove('pc');
    expect((await sweep()).instances, <String>['plugin/lobby']);

    links.store.save(testMachine().copyWith(name: 'Tower'));
    final MonitorSnapshot snapshot = await sweep();
    expect(snapshot.machines.last.name, 'Tower');
    expect(snapshot.displayNameFor('pc:plugin/lobby'), 'lobby on Tower');
  });

  test('a new name applies without another connection', () async {
    links.store.save(testMachine());
    await sweep();
    final MachineConnection before = links.connection(testMachine());

    links.store.save(testMachine().copyWith(name: 'Tower'));
    final MonitorSnapshot snapshot = await sweep();

    expect(snapshot.machines.last.name, 'Tower');
    expect(links.connection(links.store.require('pc')), same(before));
  });

  test('refresh reads over the connection that replaced an old one', () async {
    links.store.save(testMachine());
    await sweep();
    await links.forget('pc');
    there[ConsumerProfile.plugin]!.answer(
      'runtime metrics',
      _row('lobby', port: 25599),
    );

    await fleet.refresh('pc');

    expect(fleet.latest('pc:plugin/lobby')?.port, 25599);
  });

  test('refresh waits for a reading taken after the call', () async {
    links.store.save(testMachine());
    await sweep();
    there[ConsumerProfile.plugin]!.answer(
      'runtime metrics',
      _row('lobby', state: RuntimeState.stopped),
    );

    await fleet.refresh('pc');

    expect(fleet.latest('pc:plugin/lobby')!.state, RuntimeState.stopped);
  });
}
