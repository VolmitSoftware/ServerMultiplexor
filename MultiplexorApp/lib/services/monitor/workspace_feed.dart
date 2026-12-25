import '../../models/consumer_profile.dart';
import '../../utils/process_runner.dart';
import '../server_commands.dart';
import '../wizard_network.dart';
import 'local_monitor_feed.dart';
import 'monitor_frame_util.dart';
import 'monitor_network_tree.dart';
import 'trend_store.dart';

/// The servers and Velocity networks of one workspace, read through its
/// commands.
final class WorkspaceFeed {
  WorkspaceFeed(
    this.sources, {
    Map<ConsumerProfile, TrendStore> stores =
        const <ConsumerProfile, TrendStore>{},
    Duration? historyWindow,
    int ringCapacity = 900,
  }) : servers = LocalMonitorFeed(
         captureMetrics: (ConsumerProfile profile) =>
             _metrics(sources[profile]!),
         capturePrimary: (ConsumerProfile profile) =>
             _primary(sources[profile]!),
         stores: stores,
         historyWindow: historyWindow,
         ringCapacity: ringCapacity,
       );

  final Map<ConsumerProfile, ServerCommands> sources;
  final LocalMonitorFeed servers;
  List<WizardNetwork> _networks = const <WizardNetwork>[];
  bool _networksStale = false;

  /// Names the servers before the first readings arrive.
  Future<void> loadInventory() async {
    for (final ConsumerProfile profile in sources.keys) {
      final CapturedResult result = await sources[profile]!.capture(<String>[
        'instance',
        'list',
      ]);
      if (result.success) servers.seedInventory(profile, result.stdout);
    }
  }

  Future<void> loadNetworks() async {
    try {
      final CapturedResult result = await sources[ConsumerProfile.plugin]!
          .capture(<String>['network', 'list', '--json']);
      _networksStale = !result.success;
      if (result.success) _networks = WizardNetwork.parseList(result.stdout);
    } on Exception {
      _networksStale = true;
    }
  }

  MonitorSnapshot snapshot({String? projectSummary}) => servers.snapshot(
    projectSummary: projectSummary,
    networks: <MonitorNetworkGroup>[
      for (final WizardNetwork network in _networks) network.monitorGroup,
    ],
    advertisedEndpoints: <String, String>{
      for (final WizardNetwork network in _networks)
        network.proxy: network.address,
    },
    networkTopologyStale: _networksStale,
  );

  static Future<String> _metrics(ServerCommands source) async {
    final CapturedResult result = await source.capture(<String>[
      'runtime',
      'metrics',
    ]);
    if (result.success) return result.stdout;
    throw StateError(
      result.stderr.trim().isEmpty
          ? 'Metrics capture failed (exit ${result.exitCode})'
          : result.stderr.trim(),
    );
  }

  static Future<String?> _primary(ServerCommands source) async {
    final CapturedResult result = await source.capture(<String>[
      'instance',
      'current',
    ]);
    if (result.exitCode == 1 &&
        result.stdout.trim().isEmpty &&
        result.stderr.trim().isEmpty) {
      return null;
    }
    if (!result.success) {
      throw StateError('Could not read the primary server.');
    }
    return result.stdout.trim();
  }
}
