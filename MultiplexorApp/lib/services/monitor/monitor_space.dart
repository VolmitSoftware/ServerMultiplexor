import '../../utils/terminal/space.dart';
import '../../utils/terminal/theme.dart';
import '../runtime_state.dart';
import 'metric_sample.dart';
import 'monitor_frame_util.dart';
import 'monitor_groups.dart';
import 'monitor_hitbox.dart';

/// The static content and hitboxes are reused between telemetry updates.
/// [cover] draws what lies over the sky, which goes on moving around it.
final class NebulaFrame extends MonitorFrame {
  NebulaFrame(
    this.layer, {
    required super.hitboxes,
    required int tick,
    this.cover = _bare,
  }) : super(rows: cover(layer.rowsAt(tick)));

  final NebulaLayer layer;
  final List<String> Function(List<String> rows) cover;
  static const interval = NebulaLayer.interval;
  static List<String> _bare(List<String> rows) => rows;
  String textAt(int tick) => cover(layer.rowsAt(tick)).join('\n');
}

/// The listed servers as the orbit scene draws them.
List<SpaceBody> spaceBodies(
  MonitorSnapshot snapshot,
  MonitorTheme theme, {
  String? focused,
}) => <SpaceBody>[
  for (final String id in snapshot.instances)
    _body(id, snapshot.latestFor(id), snapshot, theme, id == focused),
];

SpaceBody _body(
  String id,
  MetricSample? sample,
  MonitorSnapshot snapshot,
  MonitorTheme theme,
  bool focused,
) {
  final int? used = sample?.rssBytes;
  final int? limit = sample?.memoryLimitBytes;
  final bool live = sample != null && sample.state != RuntimeState.stopped;
  return SpaceBody(
    name: monitorPlainText(snapshot.displayNameFor(id)),
    tone: snapshot.view == MonitorView.remote
        ? theme.accent
        : monitorConsumerTone(snapshot.consumerFor(id), theme),
    live: live,
    focused: focused,
    pending: snapshot.pending.containsKey(id),
    load: live ? ((sample.cpuPercent ?? 0) / 100).clamp(0, 1).toDouble() : 0,
    size: !live || used == null || limit == null || limit <= 0
        ? 0
        : (used / limit).clamp(0, 1).toDouble(),
  );
}

/// What passed between two readings of the fleet. A server without an earlier
/// reading says nothing about when it started.
List<SpaceSignal> spaceSignals(
  Map<String, RuntimeState> before,
  Map<String, RuntimeState> after,
) => <SpaceSignal>[
  for (final MapEntry<String, RuntimeState>(:String key, :RuntimeState value)
      in after.entries)
    if (before[key] case final RuntimeState known when known != value)
      if (value == RuntimeState.running)
        SpaceSignal.started
      else if (value == RuntimeState.stopped)
        SpaceSignal.stopped,
];
