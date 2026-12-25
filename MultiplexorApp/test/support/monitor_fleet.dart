import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/runtime_state.dart';

final DateTime fleetTime = DateTime.utc(2026, 12, 23, 20);

/// Four plugin servers and a Fabric one: lobby and survival run, creative
/// starts, skyblock and modded are stopped.
MonitorSnapshot fleet({
  Map<String, String> pending = const {},
  String? without,
}) {
  MetricSample sample(
    String id,
    RuntimeState state, {
    double? cpu,
    int? memory,
    int? players,
    int port = 25565,
  }) => MetricSample(
    ts: fleetTime,
    instance: id,
    state: state,
    port: port,
    cpuPercent: cpu,
    rssBytes: memory,
    players: players,
    maxPlayers: players == null ? null : 20,
    version: '26.3',
    logPath: '/logs/$id.log',
  );
  final List<MetricSample> samples = <MetricSample>[
    sample('lobby', RuntimeState.running, cpu: 12, memory: 2 << 30, players: 3),
    sample(
      'survival',
      RuntimeState.running,
      cpu: 80,
      memory: 6 << 30,
      players: 1,
      port: 25566,
    ),
    sample('creative', RuntimeState.starting, port: 25567),
    sample('skyblock', RuntimeState.stopped, port: 25568),
    sample('modded', RuntimeState.stopped, port: 25569),
  ].where((MetricSample sample) => sample.instance != without).toList();
  return MonitorSnapshot(
    instances: <String>[
      for (final MetricSample sample in samples) sample.instance,
    ],
    history: <String, List<MetricSample>>{
      for (final MetricSample sample in samples)
        sample.instance: <MetricSample>[sample],
    },
    consumerName: 'plugin',
    groupedLocal: true,
    instanceConsumers: const <String, ConsumerProfile>{
      'modded': ConsumerProfile.fabric,
    },
    primaryInstances: const <String>{'lobby'},
    pending: pending,
  );
}

/// Servers on this computer, on the PC, and on a box that is offline.
MonitorSnapshot machineFleet() {
  MetricSample sample(
    String id,
    RuntimeState state, {
    double? cpu,
    int? players,
    int port = 25565,
  }) => MetricSample(
    ts: fleetTime,
    instance: id,
    state: state,
    port: port,
    cpuPercent: cpu,
    players: players,
    maxPlayers: players == null ? null : 20,
    version: '26.3',
  );
  final List<MetricSample> samples = <MetricSample>[
    sample('plugin/lobby', RuntimeState.running, cpu: 12, players: 3),
    sample('plugin/arena', RuntimeState.stopped, port: 25566),
    sample('pc:plugin/lobby', RuntimeState.running, cpu: 80, players: 1),
    sample('pc:fabric/modded', RuntimeState.stopped, port: 25569),
    sample('ohio:plugin/survival', RuntimeState.running, cpu: 40, players: 9),
  ];
  return MonitorSnapshot(
    instances: <String>[
      for (final MetricSample sample in samples) sample.instance,
    ],
    history: <String, List<MetricSample>>{
      for (final MetricSample sample in samples)
        sample.instance: <MetricSample>[sample],
    },
    displayNames: <String, String>{
      for (final MetricSample sample in samples)
        sample.instance: sample.instance.split('/').last,
    },
    machines: const <MonitorMachine>[
      MonitorMachine(
        id: 'local',
        name: 'This Mac',
        status: MonitorMachine.onlineStatus,
        servers: 2,
        running: 1,
      ),
      MonitorMachine(
        id: 'pc',
        name: 'PC',
        status: MonitorMachine.onlineStatus,
        servers: 2,
        running: 1,
      ),
      MonitorMachine(
        id: 'ohio',
        name: 'Ohio box',
        status: MonitorMachine.offlineStatus,
        problem: 'Connection timed out',
        servers: 1,
        running: 1,
      ),
    ],
    operationBlockReasons: const <String, String>{
      'ohio:plugin/survival': 'Ohio box is offline',
    },
    consumerName: 'plugin',
    groupedLocal: true,
    instanceConsumers: const <String, ConsumerProfile>{
      'pc:fabric/modded': ConsumerProfile.fabric,
    },
    primaryInstances: const <String>{'plugin/lobby'},
  );
}
