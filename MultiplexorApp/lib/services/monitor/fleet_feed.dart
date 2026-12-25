import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../models/consumer_profile.dart';
import '../machines/machine.dart';
import '../machines/machine_connection.dart';
import '../machines/machine_links.dart';
import '../runtime_state.dart';
import '../server_commands.dart';
import 'metric_sample.dart';
import 'metrics_sampler.dart';
import 'monitor_frame_util.dart';
import 'trend_store.dart';
import 'workspace_feed.dart';

/// The servers of this computer and of every added machine in one list.
///
/// Each machine is read at its own pace: a sweep waits for this computer
/// only, so a slow or missing machine shows older readings and nothing else.
final class FleetFeed implements MonitorMetricsSource {
  FleetFeed({
    required this.local,
    required this.links,
    this.trends,
    this.historyWindow,
    this.ringCapacity = 900,
  });

  final WorkspaceFeed local;
  final MachineLinks links;

  /// Where the history of other machines is kept, null to keep none.
  final Directory? trends;
  final Duration? historyWindow;
  final int ringCapacity;
  Map<String, _MachineFeed> _machines = <String, _MachineFeed>{};

  /// Why the list of machines could not be read.
  String? _problem;

  @override
  Future<void> sweep() async {
    _syncMachines();
    for (final _MachineFeed machine in _machines.values) {
      unawaited(machine.refresh());
    }
    await local.servers.sweep();
  }

  /// Completes once no machine is being read.
  Future<void> settle() => Future.wait(<Future<void>>[
    for (final _MachineFeed machine in _machines.values) ?machine.running,
  ]);

  /// Reads the machine [id] again, so a finished command shows its result.
  Future<void> refresh(String id) async {
    _syncMachines();
    final _MachineFeed? machine = _machines[id];
    await machine?.running;
    await machine?.refresh();
  }

  void _syncMachines() {
    final List<Machine> saved;
    try {
      saved = links.machines;
      _problem = null;
    } on Exception catch (error) {
      _problem = '$error';
      return;
    }
    _machines = <String, _MachineFeed>{
      for (final Machine machine in saved) machine.id: _feedFor(machine),
    };
  }

  _MachineFeed _feedFor(Machine machine) {
    final MachineConnection connection = links.connection(machine);
    final _MachineFeed? known = _machines[machine.id];
    if (known != null && identical(known.connection, connection)) return known;
    return _MachineFeed(
      connection,
      WorkspaceFeed(
        <ConsumerProfile, ServerCommands>{
          for (final ConsumerProfile profile in ConsumerProfile.values)
            profile: links.commands(machine, profile),
        },
        stores: <ConsumerProfile, TrendStore>{
          if (trends case final Directory folder)
            for (final ConsumerProfile profile in ConsumerProfile.values)
              profile: TrendStore(
                Directory(p.join(folder.path, machine.id, profile.shortName)),
              ),
        },
        historyWindow: historyWindow,
        ringCapacity: ringCapacity,
      ),
    );
  }

  @override
  List<MetricSample> history(String instance) {
    final (String? machine, String server) = _split(instance);
    final WorkspaceFeed? feed = machine == null
        ? local
        : _machines[machine]?.workspace;
    return feed?.servers.history(server) ?? const <MetricSample>[];
  }

  @override
  MetricSample? latest(String instance) {
    final (String? machine, String server) = _split(instance);
    if (machine == null) return local.servers.latest(server);
    final _MachineFeed? feed = _machines[machine];
    return feed == null || feed.blocked != null
        ? null
        : feed.workspace.servers.latest(server);
  }

  @override
  Future<void> retain(Iterable<String> instances) async {
    final Map<String?, List<String>> kept = <String?, List<String>>{};
    for (final String instance in instances) {
      final (String? machine, String server) = _split(instance);
      kept.putIfAbsent(machine, () => <String>[]).add(server);
    }
    await local.servers.retain(kept[null] ?? const <String>[]);
    for (final MapEntry<String, _MachineFeed> machine
        in _machines.entries.toList()) {
      await machine.value.workspace.servers.retain(
        kept[machine.key] ?? const <String>[],
      );
    }
  }

  MonitorSnapshot snapshot({String? projectSummary}) {
    final MonitorSnapshot here = local.snapshot(projectSummary: projectSummary);
    if (_machines.isEmpty) {
      return here.withError(_problem);
    }
    final Map<String, MonitorSnapshot> others = <String, MonitorSnapshot>{
      for (final MapEntry<String, _MachineFeed> machine in _machines.entries)
        machine.key: machine.value.workspace.snapshot(),
    };
    Map<String, T> joined<T>(
      Map<String, T> Function(MonitorSnapshot snapshot) values,
    ) => <String, T>{
      ...values(here),
      for (final MapEntry<String, MonitorSnapshot> other in others.entries)
        for (final MapEntry<String, T> value in values(other.value).entries)
          '${other.key}:${value.key}': value.value,
    };
    return MonitorSnapshot(
      instances: <String>[
        ...here.instances,
        for (final MapEntry<String, MonitorSnapshot> other in others.entries)
          for (final String id in other.value.instances) '${other.key}:$id',
      ],
      machines: <MonitorMachine>[
        _heading(
          localMachine,
          thisMachineName,
          here,
          status: MonitorMachine.onlineStatus,
        ),
        for (final MapEntry<String, _MachineFeed> machine in _machines.entries)
          _heading(
            machine.key,
            machine.value.name,
            others[machine.key]!,
            status: machine.value.status,
            problem: machine.value.problem ?? others[machine.key]!.captureError,
          ),
      ],
      history: joined((MonitorSnapshot part) => part.history),
      consumerName: here.consumerName,
      displayNames: joined((MonitorSnapshot part) => part.displayNames),
      instanceConsumers: joined(
        (MonitorSnapshot part) => part.instanceConsumers,
      ),
      primaryInstances: <String>{
        ...here.primaryInstances,
        for (final MapEntry<String, MonitorSnapshot> other in others.entries)
          for (final String id in other.value.primaryInstances)
            '${other.key}:$id',
      },
      flags: joined((MonitorSnapshot part) => part.flags),
      networkRows: joined((MonitorSnapshot part) => part.networkRows),
      advertisedEndpoints: joined(
        (MonitorSnapshot part) => part.advertisedEndpoints,
      ),
      operationBlockReasons: <String, String>{
        for (final MapEntry<String, _MachineFeed> machine in _machines.entries)
          if (machine.value.blocked case final String reason)
            for (final String id in others[machine.key]!.instances)
              '${machine.key}:$id': reason,
      },
      groupedLocal: true,
      projectSummary: here.projectSummary,
      captureError: _problem ?? here.captureError,
      lastSuccessfulCapture: here.lastSuccessfulCapture,
      networkTopologyStale: here.networkTopologyStale,
    );
  }

  static MonitorMachine _heading(
    String id,
    String name,
    MonitorSnapshot part, {
    required String status,
    String? problem,
  }) => MonitorMachine(
    id: id,
    name: name,
    status: status,
    problem: problem,
    servers: part.instances.length,
    running: part.instances
        .where(
          (String id) => switch (part.latestFor(id)?.state) {
            null || RuntimeState.stopped => false,
            _ => true,
          },
        )
        .length,
  );

  static (String?, String) _split(String instance) {
    final int colon = instance.indexOf(':');
    return colon < 0
        ? (null, instance)
        : (instance.substring(0, colon), instance.substring(colon + 1));
  }
}

final class _MachineFeed {
  _MachineFeed(this.connection, this.workspace);

  final MachineConnection connection;
  final WorkspaceFeed workspace;

  Future<void>? get running => _running;
  Future<void>? _running;

  String get name => connection.machine.name;

  /// Never throws: the connection and the servers keep their own errors.
  Future<void> refresh() =>
      _running ??= _refresh().whenComplete(() => _running = null);

  Future<void> _refresh() async {
    try {
      await connection.connect();
    } on MachineOffline {
      return;
    }
    await Future.wait(<Future<void>>[
      workspace.servers.sweep(),
      workspace.loadNetworks(),
    ]);
  }

  String get status => switch (connection.state) {
    MachineState.online => MonitorMachine.onlineStatus,
    MachineState.updateNeeded => 'update needed',
    MachineState.offline => MonitorMachine.offlineStatus,
    // Every retry passes through here; only the first one is news.
    MachineState.idle || MachineState.connecting =>
      connection.problem == null ? 'connecting' : MonitorMachine.offlineStatus,
  };

  String? get problem =>
      connection.state == MachineState.updateNeeded ? null : connection.problem;

  /// Why nothing can be done to its servers now.
  String? get blocked => switch (status) {
    MonitorMachine.onlineStatus => null,
    'update needed' => 'Multiplexor on $name needs an update',
    'connecting' => 'Connecting to $name',
    _ => '$name is offline',
  };
}
