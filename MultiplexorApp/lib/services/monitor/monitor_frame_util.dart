/// Frame primitives shared by every monitor view.
///
/// The dashboard (`monitor_model.dart`), the landing panels it composes
/// (`monitor_landing.dart`) and the single-instance detail view
/// (`monitor_detail_model.dart`) are separate layouts over the same
/// vocabulary: one snapshot type, one size floor, one resize card, one
/// padding rule, one set of `n/a`-disciplined cell formatters, one spinner
/// and one range label. They live here so the builders can never drift apart
/// on any of them.
///
/// Everything in this library is pure: no clock reads and no IO.
library;

import '../../utils/duration_format.dart';
import '../../models/consumer_profile.dart';
import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/panel.dart';
import '../../utils/terminal/theme.dart';
import 'metric_sample.dart';
import 'monitor_hitbox.dart';
import 'monitor_network_tree.dart';

/// The smallest terminal the dashboard will render into. Below either bound
/// the frame degrades to [buildResizeRequiredFrame] rather than emitting a
/// squeezed, misleading layout.
const int monitorMinColumns = 40;
const int monitorMinLines = 12;

/// The flags of an instance nothing is known about: an instance whose row
/// never made it into a capture is treated as neither locked nor isolated.
///
/// This fails open — an unread locked instance offers LOCK and keeps its
/// destructive chips live — and that is deliberate. These flags decide what
/// a *card* draws, not what a command permits: `instance delete` and
/// `instance reset` both call `_ensureUnlocked` themselves, so a click that
/// reaches a locked instance is refused at the command layer with its PIN
/// prompt intact. Failing closed instead would mean a missed capture
/// silently greys out working buttons and offers UNLOCK on an unlocked
/// instance — a worse lie, and one nothing downstream corrects.
const InstanceFlags _defaultFlags = InstanceFlags(
  locked: false,
  isolated: false,
);

/// Which fleet the dashboard is currently presenting.
enum MonitorView { local, remote }

/// A heading in the list: this computer or an added machine.
final class MonitorMachine {
  const MonitorMachine({
    required this.id,
    required this.name,
    required this.status,
    required this.servers,
    required this.running,
    this.problem,
  });

  static const String onlineStatus = 'online';
  static const String offlineStatus = 'offline';

  final String id;
  final String name;
  final String status;

  /// Why it does not answer, or what it failed to read.
  final String? problem;
  final int servers;
  final int running;

  bool get online => status == onlineStatus;
}

/// Everything the dashboard needs to draw one frame: which instances exist,
/// their metric history (chronological, oldest first), their lock/isolation
/// flags, the active consumer profile's name, and which instance is the
/// active one.
class MonitorSnapshot {
  const MonitorSnapshot({
    required this.instances,
    required this.history,
    required this.consumerName,
    this.flags = const <String, InstanceFlags>{},
    this.activeInstance,
    this.view = MonitorView.local,
    this.displayNames = const <String, String>{},
    this.advertisedEndpoints = const <String, String>{},
    this.bindEndpoints = const <String, String>{},
    this.operationBlockReasons = const <String, String>{},
    this.captureError,
    this.lastSuccessfulCapture,
    this.networkRows = const <String, MonitorNetworkRow>{},
    this.networkTopologyStale = false,
    this.groupedLocal = false,
    this.projectSummary,
    this.instanceConsumers = const <String, ConsumerProfile>{},
    this.primaryInstances = const <String>{},
    this.pending = const {},
    this.machines = const <MonitorMachine>[],
  });

  /// This computer, then the added machines. Empty without added ones.
  final List<MonitorMachine> machines;

  /// The machine [instance] is on, null while the list has no machines.
  MonitorMachine? machineFor(String instance) {
    if (machines.isEmpty) return null;
    final int colon = instance.indexOf(':');
    if (colon < 0) return machines.first;
    final String id = instance.substring(0, colon);
    return machines.where((MonitorMachine item) => item.id == id).firstOrNull;
  }

  /// The added machine [instance] is on, null for this computer.
  MonitorMachine? addedMachineFor(String instance) =>
      instance.contains(':') ? machineFor(instance) : null;

  /// Whether the readings of [instance] are current.
  bool reachable(String instance) => machineFor(instance)?.online ?? true;

  /// Instance names in display order.
  final List<String> instances;

  final String? captureError;
  final DateTime? lastSuccessfulCapture;
  final Map<String, MonitorNetworkRow> networkRows;
  final bool networkTopologyStale;
  final bool groupedLocal;
  final String? projectSummary;
  final Map<String, ConsumerProfile> instanceConsumers;
  final Set<String> primaryInstances;

  /// UI progress by stable identity. Never folded into sampled history.
  final Map<String, String> pending;

  ConsumerProfile consumerFor(String instance) =>
      instanceConsumers[instance] ??
      ConsumerProfile.parse(consumerName) ??
      ConsumerProfile.plugin;

  bool isPrimary(String instance) =>
      primaryInstances.contains(instance) || activeInstance == instance;

  int? portFor(String instance) => latestFor(instance)?.port;

  /// Metric history per instance, oldest sample first. An instance with no
  /// entry (or an empty list) has no readings yet and renders as such —
  /// never as zeros.
  final Map<String, List<MetricSample>> history;

  /// Name of the consumer profile the workspace is pointed at.
  final String consumerName;

  /// Lock and isolation flags per instance. An instance with no entry has no
  /// known flags and reads as unlocked and shared — see [flagsFor].
  final Map<String, InstanceFlags> flags;

  /// The instance marked active in the workspace, if any.
  final String? activeInstance;

  /// The provider tab whose servers these readings belong to.
  final MonitorView view;

  /// Human names keyed by the stable identifiers in [instances].
  final Map<String, String> displayNames;

  /// Provider-advertised endpoints. They are never inferred from bind
  /// addresses because aliases and NAT can change both host and port.
  final Map<String, String> advertisedEndpoints;

  /// Interface addresses the server process actually binds, when known.
  final Map<String, String> bindEndpoints;

  /// Why provider operations are unavailable for a server, keyed by its
  /// stable identifier. A reason disables power and command actions while
  /// leaving read-only navigation available.
  final Map<String, String> operationBlockReasons;

  String nameFor(String instance) =>
      monitorPlainText(displayNames[instance] ?? instance);

  /// [nameFor] with the machine, for places that show no machine of their
  /// own: two machines may have a server of the same name.
  String displayNameFor(String instance) => switch (addedMachineFor(instance)) {
    null => nameFor(instance),
    final MonitorMachine machine =>
      '${nameFor(instance)} on ${monitorPlainText(machine.name)}',
  };

  String? advertisedEndpointFor(String instance) =>
      advertisedEndpoints[instance];

  String? bindEndpointFor(String instance) => bindEndpoints[instance];

  /// Every advertised endpoint for [instance], in provider order.
  List<String> advertisedEndpointsFor(String instance) =>
      _endpointList(advertisedEndpoints[instance]);

  /// Every bind endpoint for [instance], in provider order.
  List<String> bindEndpointsFor(String instance) =>
      _endpointList(bindEndpoints[instance]);

  String? operationBlockReasonFor(String instance) =>
      operationBlockReasons[instance];

  /// [instance]'s history, or an empty list when it has none.
  List<MetricSample> historyFor(String instance) =>
      history[instance] ?? const <MetricSample>[];

  /// [instance]'s flags, or unlocked-and-shared when none are known.
  InstanceFlags flagsFor(String instance) => flags[instance] ?? _defaultFlags;

  /// [instance]'s most recent sample, or null when it has none or its machine
  /// cannot be reached: nothing says then that it still runs.
  MetricSample? latestFor(String instance) =>
      reachable(instance) ? lastKnownFor(instance) : null;

  /// [instance]'s most recent sample, however old.
  MetricSample? lastKnownFor(String instance) =>
      historyFor(instance).lastOrNull;

  /// True when the provider could not be reached, so [instances] is empty
  /// for lack of an answer rather than because the fleet is.
  bool get unavailable =>
      view == MonitorView.remote && consumerName == 'remote:not connected';

  /// This snapshot with every history cut to [monitorHistorySince] `start`.
  MonitorSnapshot windowed(DateTime start, {Map<String, String>? pending}) =>
      _copy(
        pending: pending,
        history: <String, List<MetricSample>>{
          for (final MapEntry<String, List<MetricSample>> entry
              in history.entries)
            entry.key: monitorHistorySince(entry.value, start),
        },
      );

  /// This snapshot listing only [instances], in that order.
  MonitorSnapshot listing(List<String> instances) =>
      _copy(instances: instances);

  MonitorSnapshot withError(String? error) => _copy(captureError: error);

  MonitorSnapshot _copy({
    String? captureError,
    List<String>? instances,
    Map<String, List<MetricSample>>? history,
    Map<String, String>? pending,
  }) => MonitorSnapshot(
    pending: pending ?? this.pending,
    instances: instances ?? this.instances,
    history: history ?? this.history,
    consumerName: consumerName,
    flags: flags,
    activeInstance: activeInstance,
    view: view,
    displayNames: displayNames,
    advertisedEndpoints: advertisedEndpoints,
    bindEndpoints: bindEndpoints,
    operationBlockReasons: operationBlockReasons,
    captureError: captureError ?? this.captureError,
    lastSuccessfulCapture: lastSuccessfulCapture,
    networkRows: networkRows,
    networkTopologyStale: networkTopologyStale,
    groupedLocal: groupedLocal,
    projectSummary: projectSummary,
    instanceConsumers: instanceConsumers,
    primaryInstances: primaryInstances,
    machines: machines,
  );
}

List<String> _endpointList(String? encoded) {
  if (encoded == null || encoded.isEmpty) {
    return const <String>[];
  }
  return List<String>.unmodifiable(
    encoded.split('\n').where((String endpoint) => endpoint.isNotEmpty),
  );
}

/// [history] from the last sample before [start] onward, found by binary
/// search on the time-ordered history. Frames read only `[start, now]`; the
/// one earlier sample lets [chartWindowStart] see the same run edge it sees
/// in the full history. Returns [history] itself when nothing is cut.
List<MetricSample> monitorHistorySince(
  List<MetricSample> history,
  DateTime start,
) {
  int low = 0;
  int high = history.length;
  while (low < high) {
    final int mid = (low + high) >> 1;
    if (history[mid].ts.isBefore(start)) {
      low = mid + 1;
    } else {
      high = mid;
    }
  }
  final int from = low == 0 ? 0 : low - 1;
  return from == 0 ? history : history.sublist(from);
}

/// The narrowest window a chart is ever fitted to.
const Duration _minChartWindow = Duration(minutes: 1);

/// A pause between readings longer than this ends a run: the server was
/// stopped or nothing was watching it.
const Duration _maxRunGap = Duration(minutes: 10);

/// Where a server's charts start: `now - range`, unless its current run of
/// readings began later, as for a server that just started or restarted.
/// The charts then begin at the run's first reading, never less than a
/// minute back, so the plot is not mostly empty space. A sample without
/// readings, or a gap over [_maxRunGap], ends a run. [history] is in time
/// order.
DateTime chartWindowStart({
  required List<MetricSample> history,
  required DateTime now,
  required Duration range,
}) {
  final DateTime windowStart = now.subtract(range);
  DateTime? runStart;
  DateTime? previous;
  for (final MetricSample sample in history) {
    if (sample.ts.isAfter(now)) break;
    final bool reading =
        sample.tps != null ||
        sample.cpuPercent != null ||
        sample.rssBytes != null;
    if (!reading) {
      runStart = null;
      previous = null;
      continue;
    }
    if (previous == null || sample.ts.difference(previous) > _maxRunGap) {
      runStart = sample.ts;
    }
    previous = sample.ts;
  }
  if (runStart == null || !runStart.isAfter(windowStart)) return windowStart;
  final DateTime latestStart = now.subtract(_minChartWindow);
  final DateTime fitted = runStart.isBefore(latestStart)
      ? runStart
      : latestStart;
  return fitted.isBefore(windowStart) ? windowStart : fitted;
}

/// The short label for a chart/window [range]: the cycled ranges get
/// their canonical names, anything else falls back to a compact duration.
String rangeLabel(Duration range) => switch (range.inMinutes) {
  15 => '15m',
  60 => '1h',
  360 => '6h',
  1440 => '24h',
  10080 => '7d',
  _ => formatCompactDuration(range),
};

/// The busy-spinner glyph for [frame] from [theme]'s glyph set.
///
/// A negative frame means the provider is idle and deliberately renders a
/// blank cell. The badge keeps its width without animating an idle dashboard.
String monitorSpinner(MonitorTheme theme, int frame) {
  if (frame < 0) {
    return ' ';
  }
  final List<String> spinner = theme.glyphs.spinner;
  return spinner[frame % spinner.length];
}

/// Forces [rows] to exactly [lines] rows of exactly [columns] visible
/// columns: long rows are clipped, short rows padded, missing rows emitted
/// as all-spaces. Every frame builder ends with this so a frame can never
/// scroll or wrap the terminal it is painted into.
List<String> padMonitorFrame({
  required List<String> rows,
  required int columns,
  required int lines,
}) {
  final int width = columns < 0 ? 0 : columns;
  return List<String>.generate(
    lines < 0 ? 0 : lines,
    (int index) => index >= rows.length
        ? ' ' * width
        : Ansi.padVisible(Ansi.clipVisible(rows[index], width), width),
  );
}

/// Pads [frame] to exactly [lines] rows of exactly [columns] visible columns
/// via [padMonitorFrame], and clips its hitboxes to the same rectangle: a
/// hitbox over a row or a column that padding clipped away can never be
/// clicked, so it has no business surviving in the result.
///
/// A hitbox past the last row, or starting past the last column, is dropped
/// whole; one that merely runs past the right edge keeps the columns that
/// were actually painted.
MonitorFrame padFrame(
  MonitorFrame frame, {
  required int columns,
  required int lines,
}) {
  final int width = columns < 0 ? 0 : columns;
  final List<MonitorHitbox> clipped = <MonitorHitbox>[];
  for (final MonitorHitbox hitbox in frame.hitboxes) {
    if (hitbox.row >= lines || hitbox.colStart >= width) {
      continue;
    }
    clipped.add(
      hitbox.colEnd <= width
          ? hitbox
          : MonitorHitbox(
              id: hitbox.id,
              row: hitbox.row,
              colStart: hitbox.colStart,
              colEnd: width,
              kind: hitbox.kind,
            ),
    );
  }
  return MonitorFrame(
    rows: padMonitorFrame(rows: frame.rows, columns: columns, lines: lines),
    hitboxes: clipped.toList(growable: false),
  );
}

final RegExp _controlCharacters = RegExp(r'[\x00-\x1f\x7f-\x9f]');

/// What the Projects tab shows of the build [summary]: how many builds need
/// someone, or how many run. [rest] is everything the badge leaves out.
({String badge, bool issue, String rest}) splitProjectNews(String? summary) {
  final List<String> parts = monitorPlainText(
    summary ?? '',
  ).split(' · ').where((String part) => part.isNotEmpty).toList();
  final RegExpMatch? issues = parts.isEmpty
      ? null
      : RegExp(r'^! (\d+) ').firstMatch(parts.first);
  final int building = parts.indexWhere(
    (String part) => RegExp(r'^\d+ building$').hasMatch(part),
  );
  final String badge;
  if (issues != null) {
    badge = '!${issues[1]}';
    parts.removeAt(0);
  } else if (building >= 0) {
    badge = parts.removeAt(building);
  } else {
    badge = '';
  }
  return (badge: badge, issue: issues != null, rest: parts.join(' · '));
}

/// [text] from outside the dashboard (errors, notices, log lines, provider
/// names) made safe for one frame row: escape sequences are dropped and
/// every other control character becomes a space. A newline in a row adds
/// a screen line the frame never budgeted for, and a tab or a stray escape
/// moves the cursor past what clipping counted.
String monitorPlainText(String text) => _controlCharacters.hasMatch(text)
    ? Ansi.strip(text).replaceAll(_controlCharacters, ' ')
    : text;

/// The state name for [sample], or `no data` when nothing has been sampled
/// yet — an unsampled instance is not a stopped one.
String monitorStateText(MetricSample? sample) =>
    sample == null ? 'no data' : sample.state.name;

/// [value], or the theme's dash glyph when it is missing.
String monitorNumberText(num? value, MonitorTheme theme) =>
    value == null ? theme.glyphs.dash : '$value';

/// `<players>/<max>` for [sample], with the dash glyph standing in for
/// either half when it is missing, and for the whole field when there is no
/// player count at all.
String monitorPlayersText(MetricSample? sample, MonitorTheme theme) {
  final int? players = sample?.players;
  if (players == null) {
    return theme.glyphs.dash;
  }
  return '$players/${monitorNumberText(sample?.maxPlayers, theme)}';
}

/// [tps] to one decimal place, or the dash glyph when there is no reading.
String monitorTpsText(double? tps, MonitorTheme theme) =>
    tps == null ? theme.glyphs.dash : tps.toStringAsFixed(1);

/// A framed, centered card telling the user the terminal is too small.
/// Never throws at any size: when even the card cannot fit, the three lines
/// render as plain clipped rows.
List<String> buildResizeRequiredFrame({
  required int columns,
  required int lines,
  required MonitorTheme theme,
}) {
  final List<String> facts = <String>[
    'RESIZE REQUIRED',
    'CURRENT ${columns}x$lines',
    'MINIMUM ${monitorMinColumns}x$monitorMinLines',
  ];
  final int cardWidth =
      facts.fold<int>(0, (int a, String f) => f.length > a ? f.length : a) + 4;
  if (columns < cardWidth || lines < facts.length + 2) {
    final int top = (lines - facts.length) ~/ 2;
    return padMonitorFrame(
      rows: <String>[
        for (int index = 0; index < (top < 0 ? 0 : top); index++) '',
        ...facts,
      ],
      columns: columns,
      lines: lines,
    );
  }

  final List<String> card = renderPanel(
    title: 'TERMINAL',
    content: <String>[
      theme.paint(facts[0], '${theme.bold}${theme.danger}'),
      theme.paint(facts[1], theme.text),
      theme.paint(facts[2], theme.faint),
    ],
    width: cardWidth,
    theme: theme,
    emphasis: PanelEmphasis.danger,
  );

  final int left = (columns - cardWidth) ~/ 2;
  final int top = (lines - card.length) ~/ 2;
  return padMonitorFrame(
    rows: <String>[
      for (int index = 0; index < top; index++) '',
      for (final String row in card) '${' ' * left}$row',
    ],
    columns: columns,
    lines: lines,
  );
}
