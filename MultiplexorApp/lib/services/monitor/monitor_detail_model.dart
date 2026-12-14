import '../../utils/charts/area_chart.dart';
import '../../utils/charts/braille_chart.dart';
import '../../utils/charts/chart_scale.dart';
import '../../utils/duration_format.dart';
import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/panel.dart';
import '../../utils/terminal/theme.dart';
import 'metric_sample.dart';
import 'monitor_frame_util.dart';
import 'monitor_hitbox.dart';

/// Rows the detail header panel occupies: one content row plus its borders.
const int _headerRows = 3;

/// Rows the footer hint occupies.
const int _footerRows = 1;

/// Smallest chart panel that can carry a readable plot: two borders plus
/// three plot rows (the braille renderer's own floor).
const int _minChartPanelRows = 5;

/// Smallest log panel: two borders plus two lines of log.
const int _minLogRows = 4;

/// Largest slice of the frame the log panel takes before the charts stop
/// growing on its behalf.
const int _maxLogRows = 12;

/// The tallest a chart panel grows; rows past it go to the log, where a
/// tall terminal shows more of what the server is doing.
const int _maxChartPanelRows = 22;

/// Terminal width at or above which the charts lay out as a 2x2 grid rather
/// than stacking full width.
const int _gridMinColumns = 100;

/// Bytes in a gibibyte — the MEM chart plots GiB so its gutter stays a
/// readable number instead of a byte count.
const double _bytesPerGib = 1073741824;

const String _detailFooterHint = '[esc] back    r range    O console';

/// Splits log paths on either separator so a recorded Windows path still
/// yields its filename on a POSIX host.
final RegExp _pathSeparator = RegExp(r'[\\/]');

/// One chart in the detail grid: its panel title (with the current reading
/// when there is one), the series it plots, and the bounds pinned on its
/// vertical axis (null means auto-scaled). A single series renders as a
/// filled area; several render as lines.
class _DetailChart {
  const _DetailChart({
    required this.title,
    required this.series,
    this.forcedLow,
    this.forcedHigh,
  });

  final String title;
  final List<ChartSeries> series;
  final double? forcedLow;
  final double? forcedHigh;
}

/// Builds the single-instance detail frame: exactly [lines] rows of exactly
/// [columns] visible columns.
///
/// Below the [monitorMinColumns] x [monitorMinLines] floor the frame
/// degrades to [buildResizeRequiredFrame]. Above it: a header panel, up to
/// five charts (a 2x2 grid plus a full-width network chart from
/// [_gridMinColumns] columns, otherwise stacked full width, dropping lower
/// priority charts when the rows for a readable plot are not there), a log panel
/// filling what is left, and a one-row footer hint.
///
/// Pure: no clock reads and no IO. [now] must be UTC, matching the UTC
/// timestamps on [history]; every chart window is `[now - range, now]`.
///
/// [hoveredId] and [pressedId] are accepted but not yet consumed by any
/// layout decision — they exist so callers can thread hover/press state
/// through now; the frame renders identically regardless of their value
/// until a later change reads them.
MonitorFrame buildDetailFrame({
  required String instance,
  required List<MetricSample> history,
  required List<String> logLines,
  required int frame,
  required int columns,
  required int lines,
  required MonitorTheme theme,
  required Duration range,
  required DateTime now,
  String? hoveredId,
  String? pressedId,
  String? pending,
  String? notice,
}) {
  if (columns < monitorMinColumns || lines < monitorMinLines) {
    return MonitorFrame(
      rows: buildResizeRequiredFrame(
        columns: columns,
        lines: lines,
        theme: theme,
      ),
      hitboxes: const <MonitorHitbox>[],
    );
  }

  // Only `[now - range, now]` is ever drawn; see [monitorHistorySince].
  history = monitorHistorySince(history, now.subtract(range));
  final MetricSample? latest = history.isEmpty ? null : history.last;
  final DateTime start = chartWindowStart(
    history: history,
    now: now,
    range: range,
  );
  final bool grid = columns >= _gridMinColumns;
  final int available = lines - _headerRows - _footerRows;
  final List<int> chartHeights = _planChartHeights(
    available: available,
    grid: grid,
  );
  final int chartRows = chartHeights.fold<int>(0, (int a, int b) => a + b);
  final int logRows = available - chartRows;

  final List<String> rows = <String>[
    ..._headerPanel(
      instance: instance,
      pending: pending,
      latest: latest,
      frame: frame,
      columns: columns,
      theme: theme,
      range: range,
    ),
    ..._charts(
      heights: chartHeights,
      charts: _resolveCharts(
        history: history,
        latest: latest,
        start: start,
        now: now,
        count: grid
            ? (chartHeights.length >= 3 ? 5 : chartHeights.length * 2)
            : chartHeights.length,
      ),
      grid: grid,
      columns: columns,
      theme: theme,
      start: start,
      badge: rangeLabel(range),
      now: now,
    ),
    ..._logPanel(
      latest: latest,
      logLines: logLines,
      rows: logRows,
      columns: columns,
      theme: theme,
    ),
    if (notice != null)
      theme.paint(
        Ansi.clipVisible(monitorPlainText(notice), columns),
        theme.accent,
      )
    else
      theme.paint(
        theme.panel.isNotEmpty
            ? '  ${_wholeHints(_detailFooterHint, columns - 2)}'
            : _wholeHints(_detailFooterHint, columns),
        theme.muted,
      ),
  ];

  return padFrame(
    MonitorFrame(rows: rows, hitboxes: const <MonitorHitbox>[]),
    columns: columns,
    lines: lines,
  );
}

/// As many of [hints]' ` · `-separated hints as fit [columns], dropped whole
/// from the end so the row never ends mid-hint.
String _wholeHints(String hints, int columns) {
  final List<String> shown = hints.split(' · ');
  while (shown.length > 1 && shown.join(' · ').length > columns) {
    shown.removeLast();
  }
  return shown.join(' · ');
}

/// Splits the rows between charts and the log, then between the charts.
///
/// In grid mode each entry is one row of two charts; stacked, each entry is
/// one chart. The log keeps [_minLogRows] no matter what, and a chart is
/// only planned when it clears [_minChartPanelRows] — better two honest
/// charts than four slivers.
List<int> _planChartHeights({required int available, required bool grid}) {
  int logRows = available ~/ 4;
  if (logRows < _minLogRows) {
    logRows = _minLogRows;
  }
  if (logRows > _maxLogRows) {
    logRows = _maxLogRows;
  }
  final int area = available - logRows;
  if (area < _minChartPanelRows) {
    return const <int>[];
  }

  final int slots = grid ? 3 : 5;
  int used = slots;
  while (used > 1 && area ~/ used < _minChartPanelRows) {
    used -= 1;
  }
  if (area ~/ used < _minChartPanelRows) {
    return const <int>[];
  }

  final int base = area ~/ used;
  final int extra = area - base * used;
  return List<int>.generate(
    used,
    (int index) => _minInt(base + (index < extra ? 1 : 0), _maxChartPanelRows),
  );
}

int _minInt(int a, int b) => a < b ? a : b;

/// The [count] highest-priority charts, rendered back in canonical order.
/// TPS, memory, and network outrank CPU and players when the frame cannot
/// show all five.
List<_DetailChart> _resolveCharts({
  required List<MetricSample> history,
  required MetricSample? latest,
  required DateTime start,
  required DateTime now,
  required int count,
}) {
  // Axis ceilings follow what the charts show, `[start, now]`: a spike that
  // has scrolled out of the window must not keep flattening the plot.
  double? cpuPeak;
  double? memoryPeak;
  double? peakMaxPlayers;
  for (final MetricSample sample in history) {
    if (sample.ts.isBefore(start) || sample.ts.isAfter(now)) continue;
    final double? cpu = sample.cpuPercent;
    final int? memory = sample.rssBytes;
    final int? max = sample.maxPlayers;
    if (cpu != null && (cpuPeak == null || cpu > cpuPeak)) cpuPeak = cpu;
    if (memory != null && (memoryPeak == null || memory > memoryPeak)) {
      memoryPeak = memory.toDouble();
    }
    if (max != null && (peakMaxPlayers == null || max > peakMaxPlayers)) {
      peakMaxPlayers = max.toDouble();
    }
  }
  final int? memoryLimit = latest?.memoryLimitBytes;
  String titled(String title, String? reading) =>
      reading == null ? title : '$title $reading';
  final NetworkRateUnit? networkUnit = preferredNetworkRateUnit(history);
  final String networkTitle = switch (networkUnit) {
    NetworkRateUnit.packetsPerSecond => 'NETWORK PPS · RX/TX',
    NetworkRateUnit.bytesPerSecond => 'NETWORK KiB/s · RX/TX',
    null => 'NETWORK · RX/TX',
  };
  double? networkValue(MetricSample sample, {required bool rx}) {
    final double? value = rx
        ? networkRxRate(sample, networkUnit)
        : networkTxRate(sample, networkUnit);
    if (value == null) {
      return null;
    }
    return networkUnit == NetworkRateUnit.bytesPerSecond ? value / 1024 : value;
  }

  final List<_DetailChart> canonical = <_DetailChart>[
    _DetailChart(
      title: titled('TPS', latest?.tps?.toStringAsFixed(1)),
      series: <ChartSeries>[
        ChartSeries(
          label: 'TPS',
          points: _series(history, (MetricSample s) => s.tps),
        ),
      ],
      forcedLow: 0,
      forcedHigh: 20,
    ),
    _DetailChart(
      title: titled(
        'CPU',
        latest?.cpuPercent == null ? null : '${latest!.cpuPercent!.round()}%',
      ),
      series: <ChartSeries>[
        ChartSeries(
          label: 'CPU',
          points: _series(history, (MetricSample s) => s.cpuPercent),
        ),
      ],
      forcedLow: 0,
      forcedHigh: cpuPeak == null || cpuPeak <= 100
          ? 100
          : (cpuPeak / 50).ceil() * 50.0,
    ),
    _DetailChart(
      title: titled(
        'MEM',
        latest?.rssBytes == null ? null : formatBytes(latest!.rssBytes),
      ),
      series: <ChartSeries>[
        ChartSeries(
          label: 'MEM',
          points: _series(
            history,
            (MetricSample s) =>
                s.rssBytes == null ? null : s.rssBytes! / _bytesPerGib,
          ),
        ),
      ],
      forcedLow: 0,
      forcedHigh:
          memoryLimit != null &&
              (memoryPeak == null || memoryLimit >= memoryPeak)
          ? memoryLimit / _bytesPerGib
          : memoryPeak == null
          ? null
          : roomyCeiling(memoryPeak / _bytesPerGib),
    ),
    _DetailChart(
      title: titled('PLAYERS', latest?.players?.toString()),
      series: <ChartSeries>[
        ChartSeries(
          label: 'PLAYERS',
          points: _series(history, (MetricSample s) => s.players?.toDouble()),
        ),
      ],
      forcedLow: peakMaxPlayers == null ? null : 0,
      forcedHigh: peakMaxPlayers,
    ),
    _DetailChart(
      title: networkTitle,
      series: <ChartSeries>[
        ChartSeries(
          label: 'RX',
          points: _series(
            history,
            (MetricSample sample) => networkValue(sample, rx: true),
          ),
        ),
        ChartSeries(
          label: 'TX',
          points: _series(
            history,
            (MetricSample sample) => networkValue(sample, rx: false),
          ),
          toneIndex: 1,
        ),
      ],
      forcedLow: 0,
    ),
  ];

  const List<int> priority = <int>[0, 2, 4, 1, 3];
  final Set<int> chosen = priority.take(count).toSet();
  return <_DetailChart>[
    for (int index = 0; index < canonical.length; index++)
      if (chosen.contains(index)) canonical[index],
  ];
}

/// Maps [history] to chart points via [read], keeping nulls as gaps.
List<ChartPoint> _series(
  List<MetricSample> history,
  double? Function(MetricSample sample) read,
) {
  return <ChartPoint>[
    for (final MetricSample sample in history)
      ChartPoint(ts: sample.ts, value: read(sample)),
  ];
}

/// The header panel: the instance name inlaid in the border, a spinner and
/// range badge, and one `n/a`-disciplined roll-up row of the latest sample.
List<String> _headerPanel({
  required String instance,
  required String? pending,
  required MetricSample? latest,
  required int frame,
  required int columns,
  required MonitorTheme theme,
  required Duration range,
}) {
  final double? tps = latest?.tps;
  final int? uptime = latest?.uptimeSeconds;
  final NetworkRateUnit? networkUnit = latest == null
      ? null
      : preferredNetworkRateUnit(<MetricSample>[latest]);
  final double? networkRx = latest == null
      ? null
      : networkRxRate(latest, networkUnit);
  final double? networkTx = latest == null
      ? null
      : networkTxRate(latest, networkUnit);
  final List<String> facts = <String>[
    'STATE ${theme.paint(pending ?? monitorStateText(latest), pending != null
        ? theme.warn
        : latest == null
        ? theme.faint
        : theme.statusTone(latest.state))}',
    'PORT ${monitorNumberText(latest?.port, theme)}',
    'PLAYERS ${monitorPlayersText(latest, theme)}',
    'TPS ${theme.paint(monitorTpsText(tps, theme), theme.tpsTone(tps))}',
    'CPU ${formatCpuPercent(latest?.cpuPercent)}',
    'MEM ${formatBytes(latest?.rssBytes)}',
    if (latest?.diskBytes != null) 'DISK ${formatBytes(latest?.diskBytes)}',
    'NET RX ${_networkRateText(networkRx, networkUnit)} TX ${_networkRateText(networkTx, networkUnit)}',
    'UP ${uptime == null ? 'n/a' : formatCompactDuration(Duration(seconds: uptime))}',
  ];
  // Drop trailing facts rather than let the row be clipped mid-word on a
  // narrow terminal; state, port and players always survive.
  final int inner = columns - 4;
  while (facts.length > 3 && Ansi.visibleLength(facts.join(' · ')) > inner) {
    facts.removeLast();
  }

  return renderSection(
    title: monitorPlainText(instance),
    shaded: true,
    badge: '${monitorSpinner(theme, frame)} DETAIL · ${rangeLabel(range)}',
    content: <String>[theme.paint(facts.join(' · '), theme.text)],
    width: columns,
    theme: theme,
    emphasis: PanelEmphasis.active,
  );
}

/// Renders [charts] into the planned [heights], either two per row (grid)
/// or one per row (stacked).
List<String> _charts({
  required List<int> heights,
  required List<_DetailChart> charts,
  required bool grid,
  required int columns,
  required MonitorTheme theme,
  required DateTime start,
  required String badge,
  required DateTime now,
}) {
  if (heights.isEmpty || charts.isEmpty) {
    return const <String>[];
  }
  final List<String> rows = <String>[];

  for (int index = 0; index < heights.length; index++) {
    final int height = heights[index];
    if (!grid) {
      rows.addAll(
        _chartPanel(
          chart: charts[index],
          width: columns,
          height: height,
          badge: badge,
          theme: theme,
          start: start,
          end: now,
        ),
      );
      continue;
    }
    final int leftWidth = columns ~/ 2;
    final int rightWidth = columns - leftWidth - 1;
    final int left = index * 2;
    final int right = left + 1;
    if (left >= charts.length) {
      rows.addAll(List<String>.filled(height, ' ' * columns));
      continue;
    }
    if (right >= charts.length) {
      rows.addAll(
        _chartPanel(
          chart: charts[left],
          width: columns,
          height: height,
          badge: badge,
          theme: theme,
          start: start,
          end: now,
        ),
      );
      continue;
    }
    rows.addAll(
      joinBlocks(<List<String>>[
        _chartPanel(
          chart: charts[left],
          width: leftWidth,
          height: height,
          badge: badge,
          theme: theme,
          start: start,
          end: now,
        ),
        _chartPanel(
          chart: charts[right],
          width: rightWidth,
          height: height,
          badge: badge,
          theme: theme,
          start: start,
          end: now,
        ),
      ]),
    );
  }
  return rows;
}

/// One titled chart panel, exactly [height] rows of [width] columns.
List<String> _chartPanel({
  required _DetailChart chart,
  required int width,
  required int height,
  required String badge,
  required MonitorTheme theme,
  required DateTime start,
  required DateTime end,
}) {
  return renderSection(
    title: chart.title,
    badge: badge,
    content: chart.series.length == 1
        ? renderAreaChart(
            points: chart.series.single.points,
            width: width - 4,
            height: height - 2,
            start: start,
            end: end,
            theme: theme,
            forcedLow: chart.forcedLow,
            forcedHigh: chart.forcedHigh,
          )
        : renderBrailleChart(
            series: chart.series,
            width: width - 4,
            height: height - 2,
            start: start,
            end: end,
            theme: theme,
            forcedLow: chart.forcedLow,
            forcedHigh: chart.forcedHigh,
          ),
    width: width,
    theme: theme,
  );
}

String _networkRateText(double? rate, NetworkRateUnit? unit) => switch (unit) {
  NetworkRateUnit.packetsPerSecond => formatPacketsPerSecond(rate),
  NetworkRateUnit.bytesPerSecond => formatBytesPerSecond(rate),
  null => 'n/a',
};

/// The log panel: the tail of [logLines] that fits, raw and faint. An empty
/// tail says so rather than rendering an empty box.
List<String> _logPanel({
  required MetricSample? latest,
  required List<String> logLines,
  required int rows,
  required int columns,
  required MonitorTheme theme,
}) {
  if (rows < 3) {
    return const <String>[];
  }
  final int inner = rows - 2;
  final String? logPath = latest?.logPath;
  final String badge = logPath == null || logPath.isEmpty
      ? 'no log'
      : monitorPlainText(logPath.split(_pathSeparator).last);

  final List<String> content = <String>[];
  if (logLines.isEmpty) {
    content.add(theme.paint('log empty', theme.faint));
  } else {
    final int from = logLines.length > inner ? logLines.length - inner : 0;
    for (int index = from; index < logLines.length; index++) {
      content.add(theme.paint(monitorPlainText(logLines[index]), theme.text));
    }
  }
  // Bottom-aligned: a short tail sits on the floor of the panel, where the
  // newest line always is, instead of floating at its ceiling.
  while (content.length < inner) {
    content.insert(0, '');
  }

  return renderSection(
    title: 'LOG',
    badge: badge,
    content: [
      for (final (index, line) in content.indexed)
        theme.surface(
          Ansi.padVisible(Ansi.clipVisible(line, columns - 4), columns - 4),
          index.isEven ? theme.panel : theme.alternateRow,
        ),
    ],
    width: columns,
    theme: theme,
  );
}
