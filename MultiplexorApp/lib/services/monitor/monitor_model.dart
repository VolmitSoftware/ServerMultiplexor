/// The landing frame of the command centre: the whole dashboard, composed
/// top-down from a fixed row budget.
///
/// The blocks themselves live in `monitor_landing.dart`; what is here is the
/// budget that decides how many rows each one gets, the header and footer
/// that bracket them, the two action bars, and the hitbox map the screen
/// clicks against.
///
/// Everything in this library is pure: no clock reads and no IO.
library;

import 'dart:math' as math;

import '../../utils/charts/braille_chart.dart';
import '../../utils/duration_format.dart';
import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/button.dart';
import '../../utils/terminal/control_bar.dart';
import '../../utils/terminal/panel.dart';
import '../../utils/terminal/space.dart';
import '../../utils/terminal/theme.dart';
import '../app_header.dart';
import '../instance_bulk.dart';
import '../machines/machine.dart' show localMachine;
import '../runtime_state.dart';
import 'metric_sample.dart';
import 'monitor_console_pane.dart';
import 'monitor_frame_util.dart';
import 'monitor_groups.dart';
import 'monitor_hitbox.dart';
import 'monitor_landing.dart';
import 'monitor_layout.dart';
import 'monitor_list_view.dart';
import 'monitor_space.dart';
import 'monitor_prompt.dart';
import 'monitor_prompt_row.dart';
import 'monitor_selection.dart';

part 'monitor_stacked.dart';

bool fitsStackedDashboard(int columns, int lines) =>
    columns >= 56 && lines >= 18;

/// The parts of the interactive dashboard that a snapshot does not carry.
final class MonitorControls {
  const MonitorControls({
    this.prompt,
    this.promptLabel = '',
    this.console,
    this.list,
    this.total = 0,
    this.stoppable = false,
  });

  final MonitorPrompt? prompt;

  /// Who receives what is typed, when that is not the server on screen.
  final String promptLabel;
  final ConsolePane? console;
  final MonitorListView? list;

  /// Servers in the fleet, before the list filter.
  final int total;

  /// Whether what the server in focus is busy with can end early.
  final bool stoppable;

  bool get filtered => list != null && list!.filter.trim().isNotEmpty;
}

/// The frame's fixed row budget, top-down: the header panel (a title border,
/// one facts row and a bottom border), the KPI strip, one row per action bar,
/// and the footer hint. Everything left over is the body — at the 24-line
/// floor that is 15 rows.
const int _headerRows = 3;
const int _kpiRows = 3;
const int _barRows = 1;
const int _footerRows = 1;

/// The narrowest frame the KPI strip still reads at; below it the strip
/// gives its rows to the body.
const int _kpiMinColumns = 80;

/// How the body splits between the fleet table and the selected-server card.
///
/// The card is sized to the selection's own state, and the table keeps the
/// rows its fleet needs: an idle selection has nothing to plot, so its card
/// is one quiet line ([_idleCardRows]); a live one expands into charts,
/// growing from [_minLiveCardRows] with whatever rows the fleet does not
/// need, up to [monitorLiveCardMaxRows] without a log tail and without limit
/// with one, and never pushing the table below [_minListRows] (its borders,
/// the column header and one instance row). Rows the card cannot use go
/// back to the table.
const int _minListRows = 4;
const int _idleCardRows = 3;
const int _minLiveCardRows = 8;

/// The selection action bar's chips. Which set is drawn follows the
/// selection's own state: you cannot stop what is not running, and starting
/// what already runs is not an action anyone means.
const ButtonSpec _detailButton = ButtonSpec(
  id: actDetailHitId,
  label: 'DETAIL',
);
const ButtonSpec _moreButton = ButtonSpec(id: actMoreHitId, label: 'MORE');

const List<ButtonSpec> _stoppedButtons = <ButtonSpec>[
  _detailButton,
  _moreButton,
];

const List<ButtonSpec> _liveButtons = <ButtonSpec>[
  ButtonSpec(id: actStopHitId, label: 'STOP'),
  ButtonSpec(id: actRestartHitId, label: 'RESTART'),
  ButtonSpec(id: actConsoleHitId, label: 'CONSOLE'),
  _detailButton,
  _moreButton,
];

const _homeLiveButtons = [
  ButtonSpec(id: actConsoleHitId, label: 'O CONSOLE'),
  ButtonSpec(id: actStopHitId, label: 'STOP'),
  ButtonSpec(id: actRestartHitId, label: 'RESTART'),
  _detailButton,
  _moreButton,
];

const List<ButtonSpec> _remoteLiveButtons = <ButtonSpec>[
  ButtonSpec(id: actStopHitId, label: 'STOP'),
  ButtonSpec(id: actRestartHitId, label: 'RESTART'),
  ButtonSpec(id: actConsoleHitId, label: 'CONSOLE'),
  _detailButton,
  _moreButton,
];

const List<ButtonSpec> _blockedLiveButtons = <ButtonSpec>[
  ButtonSpec(id: actStopHitId, label: 'STOP', enabled: false),
  ButtonSpec(id: actRestartHitId, label: 'RESTART', enabled: false),
  ButtonSpec(id: actConsoleHitId, label: 'CONSOLE', enabled: false),
  _detailButton,
  _moreButton,
];

const List<ButtonSpec> _blockedRemoteLiveButtons = <ButtonSpec>[
  ButtonSpec(id: actStopHitId, label: 'STOP', enabled: false),
  ButtonSpec(id: actRestartHitId, label: 'RESTART', enabled: false),
  ButtonSpec(id: actConsoleHitId, label: 'CONSOLE', enabled: false),
  _detailButton,
  _moreButton,
];

/// The workspace action bar's chips — the things that act on the workspace
/// rather than on whichever server happens to be selected.
const List<ButtonSpec> _workspaceButtons = <ButtonSpec>[
  newInstanceButton,
  ButtonSpec(id: wsProjectsHitId, label: 'PROJECTS'),
  ButtonSpec(id: wsBuildsHitId, label: 'BUILDS'),
  ButtonSpec(id: wsTuningHitId, label: 'TUNING'),
  ButtonSpec(id: wsConsolesHitId, label: 'CONSOLES'),
  ButtonSpec(id: wsMoreHitId, label: 'MORE'),
];

// Keep creation, builds and consoles together when the bar loses space.
const _homeButtons = [
  ButtonSpec(id: wsNewHitId, label: 'n + NEW'),
  ButtonSpec(id: wsProjectsHitId, label: 'p PROJECTS'),
  ButtonSpec(id: wsConsolesHitId, label: 'g CONSOLES'),
  ButtonSpec(id: wsBuildsHitId, label: 'BUILDS'),
  ButtonSpec(id: wsTuningHitId, label: 'TUNING'),
  ButtonSpec(id: wsMoreHitId, label: 'w MORE'),
];

List<ButtonSpec> _homeActions(int columns) {
  // At 40 columns, drop the plus sign to keep all three shortcuts.
  if (columns < 42) {
    return [
      const ButtonSpec(id: wsNewHitId, label: 'n NEW'),
      ..._homeButtons.skip(1).take(2),
    ];
  }
  if (columns < 53) return _homeButtons.take(3).toList();
  return _homeButtons;
}

const List<ButtonSpec> _remoteWorkspaceButtons = <ButtonSpec>[
  newInstanceButton,
  ButtonSpec(id: wsConnectHitId, label: 'CONNECTION'),
  ButtonSpec(id: wsMoreHitId, label: 'MORE'),
];

const List<ButtonSpec> _remoteEmptyWorkspaceButtons = <ButtonSpec>[
  ButtonSpec(id: wsConnectHitId, label: 'CONNECTION'),
  ButtonSpec(id: wsMoreHitId, label: 'MORE'),
];

/// Builds the full-screen dashboard frame: exactly [lines] rows of exactly
/// [columns] visible columns, ready to be painted as-is.
///
/// Below the [monitorMinColumns] x [monitorMinLines] floor the frame
/// uses compact navigation or [buildResizeRequiredFrame]. Interactive local
/// and remote views use [_StackedDashboard] when space allows.
/// The fallback and text export layout consists of a header
/// panel, a three-card KPI strip, a body (the full-width fleet table over
/// the selected server's card, split state-dependently — see
/// [_minLiveCardRows]), a state-aware selection action bar, the workspace
/// action bar, and a one-row footer hint. An empty workspace drops the
/// selection bar and spends its body on a prompt instead.
///
/// Pure: no clock reads and no IO. [now] and [clockNow] must be UTC. Sample
/// timestamps are UTC and chart windows are `[now - range, now]`; the header
/// clock is rendered in local time from [clockNow]. Keeping the two clocks
/// separate lets an unchanged chart stay byte-for-byte stable between data
/// samples while the visible clock remains current.
///
/// [hoveredId] and [pressedId] select the interaction state of whatever they
/// name: a button chip renders hovered or pressed, and a hovered server row
/// shows its selector. Both null (the `--once` snapshot) renders every
/// region in its resting state.
///
/// [notice] is the outcome a finished flow left behind; while it is set it
/// takes the footer's place, so a result is read without a key press.
/// [logLines] are the selected server's log tail; a live card with spare
/// rows shows them under its charts.
MonitorFrame buildMonitorFrame({
  required MonitorSnapshot snapshot,
  required int selectedIndex,
  required int frame,
  required int columns,
  required int lines,
  required MonitorTheme theme,
  required Duration range,
  required DateTime now,
  required DateTime clockNow,
  // Keep the full table for non-interactive exports (runtime watch --once).
  bool interactive = false,
  MonitorLayout? monitorLayout,
  Set<String> checkedInstances = const <String>{},
  String? hoveredId,
  String? pressedId,
  String? updateLabel,
  bool updateChecking = false,
  String? notice,
  Map<String, String> pending = const {},
  List<String>? logLines,
  MonitorControls controls = const MonitorControls(),
}) {
  if (snapshot.groupedLocal &&
      columns >= 24 &&
      lines >= 5 &&
      (columns < monitorMinColumns || lines < monitorMinLines)) {
    return _compactHome(
      interactive: interactive,
      snapshot: snapshot,
      selectedIndex: selectedIndex,
      columns: columns,
      lines: lines,
      theme: theme,
      hoveredId: hoveredId,
      pressedId: pressedId,
      checked: checkedInstances,
      pending: pending,
      notice: notice,
    );
  }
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

  // A seven-day history is tens of thousands of samples per server, and
  // every panel below reads only the window: cut it once, up front.
  snapshot = snapshot.windowed(now.subtract(range), pending: pending);
  final int total = snapshot.instances.length;
  final bool hasInstances = total > 0;
  final Set<String> checked = snapshot.instances
      .where(checkedInstances.contains)
      .toSet();
  final bool remoteDisconnected = snapshot.unavailable;
  final int selected = selectedIndex < 0
      ? 0
      : (selectedIndex >= total ? total - 1 : selectedIndex);

  final MonitorRollup rollup = MonitorRollup.of(
    snapshot,
    windowStart: now.subtract(range),
    windowEnd: now,
  );

  final String? selectedInstance = hasInstances
      ? snapshot.instances[selected]
      : null;
  final MetricSample? selectedLatest = selectedInstance == null
      ? null
      : snapshot.latestFor(selectedInstance);
  final bool selectedLive =
      selectedLatest != null && selectedLatest.state != RuntimeState.stopped;
  if (interactive &&
      (snapshot.groupedLocal || snapshot.view == MonitorView.remote) &&
      fitsStackedDashboard(columns, lines)) {
    return _StackedDashboard(
      snapshot,
      theme,
      columns,
      lines,
      listHidden: monitorLayout?.listHidden ?? false,
      space: monitorLayout?.space ?? SpaceBackground(),
      selected: selectedInstance,
      checked: checked,
      hovered: hoveredId,
      pressed: pressedId,
      controls: controls,
    ).render(
      tick: frame,
      now: now,
      clock: clockNow.toLocal(),
      range: range,
      rollup: rollup,
      notice: notice,
      update: updateLabel,
      checking: updateChecking,
    );
  }
  final int metadataRows = selectedInstance == null
      ? 0
      : selectedMetadataRowCount(
          snapshot: snapshot,
          instance: selectedInstance,
          inner: columns - 4,
        );
  final int cardNeed = selectedInstance == null
      ? 0
      : metadataRows + (selectedLive ? _minLiveCardRows : _idleCardRows);
  final _FrameBudget layout = _planFrameBudget(
    lines: lines,
    columns: columns,
    // Chrome is shed for the card and a list that can still scroll, never
    // just to show more rows of a long fleet.
    need:
        (!hasInstances
            ? _minListRows
            : snapshot.groupedLocal
            ? _minListRows
            : _minInt(total, 3) + 3) +
        cardNeed,
    bars: hasInstances ? _barRows * 2 : _barRows,
    keepWorkspace: snapshot.groupedLocal,
  );
  final int bodyTop = layout.headerRows + layout.kpiRows;
  final int budget = lines - bodyTop - layout.bars - _footerRows;
  final int bodyRows = budget < 0 ? 0 : budget;

  final List<String> fullHeader = _headerPanel(
    snapshot: snapshot,
    instances: total,
    frame: frame,
    columns: columns,
    theme: theme,
    range: range,
    now: clockNow,
    hoveredId: hoveredId,
    pressedId: pressedId,
  );
  final List<String> header = layout.headerRows == _headerRows
      ? fullHeader
      : snapshot.groupedLocal && snapshot.projectSummary != null
      ? [_homeTitle(snapshot, theme, columns)]
      : <String>[fullHeader.first];
  final List<String> rows = <String>[
    ...header,
    if (layout.kpiRows > 0)
      ...renderKpiStrip(rollup: rollup, columns: columns, theme: theme),
  ];
  final List<MonitorHitbox> hitboxes = <MonitorHitbox>[
    ..._headerActionHitboxes(header, snapshot.view),
  ];
  if (interactive && snapshot.groupedLocal) {
    _compactVersions(
      rows,
      hitboxes,
      snapshot,
      theme,
      columns,
      framed: layout.headerRows == _headerRows,
    );
  }

  if (selectedInstance != null) {
    final String? operationBlockReason = snapshot.operationBlockReasonFor(
      selectedInstance,
    );

    // The card's rows: sized to the selection's state, fed by the rows the
    // whole fleet does not need, and never starving the table below its own
    // floor. A body too short for even the idle card (unreachable above the
    // frame floor) gives everything to the table.
    final bool hasLog = logLines != null && logLines.isNotEmpty;
    final int liveCeiling = hasLog
        ? bodyRows
        : monitorLiveCardMaxRows + metadataRows;
    int cardRows;
    if (selectedLive) {
      cardRows = bodyRows - (total + 3);
      if (cardRows < _minLiveCardRows) {
        cardRows = _minLiveCardRows;
      }
      if (cardRows > liveCeiling) {
        cardRows = liveCeiling;
      }
    } else {
      cardRows = _idleCardRows;
    }
    final int informationFloor =
        metadataRows + (selectedLive ? _minLiveCardRows : _idleCardRows);
    if (cardRows < informationFloor) {
      cardRows = informationFloor;
    }
    final int cardCeiling = bodyRows - _minListRows;
    if (cardRows > cardCeiling) {
      cardRows = cardCeiling;
    }
    if (cardRows < _idleCardRows) {
      cardRows = 0;
    }
    if (snapshot.groupedLocal) {
      // Keep the entire list when there is room, otherwise
      // scroll the list so the selected card still shows.
      final int spare = bodyRows - (snapshot.instances.length + 3);
      final int room = bodyRows - _minListRows;
      final int cardFloor = informationFloor;
      final int summaryFloor = metadataRows + _idleCardRows;
      cardRows = spare >= cardFloor
          ? (selectedLive ? _minInt(spare, liveCeiling) : cardFloor)
          : room >= cardFloor
          ? cardFloor
          : room >= summaryFloor
          ? summaryFloor
          : 0;
    }
    final int listRows = bodyRows - cardRows;

    final MonitorPanelRender list = snapshot.groupedLocal
        ? renderLocalServerList(
            snapshot: snapshot,
            selectedIndex: selected,
            rows: listRows,
            width: columns,
            topRow: bodyTop,
            theme: theme,
            windowStart: now.subtract(range),
            windowEnd: now,
            checkedInstances: checked,
            hoveredId: hoveredId,
          )
        : renderServerList(
            snapshot: snapshot,
            rollup: rollup,
            selectedIndex: selected,
            rows: listRows,
            width: columns,
            topRow: bodyTop,
            theme: theme,
            windowStart: now.subtract(range),
            windowEnd: now,
            checkedInstances: checked,
            hoveredId: hoveredId,
          );
    rows.addAll(list.rows);
    hitboxes.addAll(list.hitboxes);

    if (cardRows > 0) {
      final MonitorPanelRender panel = renderSelectedPanel(
        snapshot: snapshot,
        selectedIndex: selected,
        rows: cardRows,
        width: columns,
        topRow: bodyTop + listRows,
        colOffset: 0,
        theme: theme,
        range: range,
        now: now,
        hoveredId: hoveredId,
        logLines: logLines,
      );
      rows.addAll(panel.rows);
      hitboxes.addAll(panel.hitboxes);
    }

    final String selectionLabel = checked.isEmpty
        ? ''
        : ' ${checked.length} SELECTED  ';
    final ButtonRowRender bar = layoutButtonRow(
      buttons: _keepLastChip(
        checked.isEmpty
            ? _selectionButtons(
                selectedLatest,
                interactive: interactive,
                busy: pending.containsKey(selectedInstance),
                operationBlockReason: operationBlockReason,
                remote: snapshot.view == MonitorView.remote,
                groupedLocal: snapshot.groupedLocal,
              )
            : <ButtonSpec>[
                for (final ButtonSpec button in _bulkButtons(snapshot, checked))
                  ButtonSpec(
                    id: button.id,
                    label: button.label.toUpperCase(),
                    danger: button.danger,
                    enabled: button.enabled,
                  ),
              ],
        columns - selectionLabel.length,
        indent: checked.isEmpty ? 1 : 0,
      ),
      width: columns - selectionLabel.length,
      theme: theme,
      hoveredId: hoveredId,
      pressedId: pressedId,
      indent: checked.isEmpty ? 1 : 0,
    );
    rows.add(
      selectionLabel.isEmpty
          ? bar.row
          : '${theme.paint(selectionLabel, '${theme.bold}${theme.accent}')}${bar.row}',
    );
    hitboxes.addAll(
      _buttonHits(bar.spans, rows.length - 1, colOffset: selectionLabel.length),
    );
  } else if (snapshot.groupedLocal) {
    MonitorPanelRender body = renderLocalServerList(
      snapshot: snapshot,
      selectedIndex: -1,
      rows: bodyRows,
      width: columns,
      topRow: bodyTop,
      theme: theme,
      windowStart: now.subtract(range),
      windowEnd: now,
      hoveredId: hoveredId,
    );
    rows.addAll(body.rows);
    hitboxes.addAll(body.hitboxes);
  } else {
    final MonitorPanelRender body = renderEmptyBody(
      rows: bodyRows,
      columns: columns,
      topRow: bodyTop,
      theme: theme,
      remoteDisconnected: remoteDisconnected,
      disconnectReason: snapshot.captureError,
      hoveredId: hoveredId,
      pressedId: pressedId,
    );
    rows.addAll(body.rows);
    hitboxes.addAll(body.hitboxes);
  }

  if (layout.bars == _barRows * 2 || !hasInstances) {
    final ButtonRowRender workspace = layoutButtonRow(
      buttons: _keepLastChip(
        snapshot.view == MonitorView.remote
            ? (remoteDisconnected
                  ? _remoteEmptyWorkspaceButtons
                  : _remoteWorkspaceButtons)
            : snapshot.groupedLocal
            ? _homeActions(columns)
            : _workspaceButtons,
        columns,
      ),
      width: columns,
      theme: theme,
      hoveredId: hoveredId,
      pressedId: pressedId,
    );
    rows.add(workspace.row);
    hitboxes.addAll(_buttonHits(workspace.spans, rows.length - 1));
  }

  final String? buttonLabel = updateLabel == null
      ? null
      : snapshot.groupedLocal &&
            columns < 48 &&
            updateLabel == 'u DEVELOPMENT BUILD'
      ? 'u DEV'
      : Ansi.clipVisible(updateLabel, columns ~/ 2 - 4);
  final int updateWidth = buttonLabel == null ? 0 : buttonLabel.length + 2;
  final int hintsWidth = columns - updateWidth - (updateWidth > 0 ? 1 : 0);
  String footer = notice == null
      ? theme.paint(
          Ansi.clipVisible(
            _footerHints(
              hintsWidth,
              snapshot.view,
              hasChecked: checked.isNotEmpty,
              groupedLocal: snapshot.groupedLocal,
              showConsole: selectedLive,
            ),
            hintsWidth,
          ),
          theme.faint,
        )
      : notice.startsWith('Failed · ')
      ? theme.paint(
          Ansi.clipVisible(monitorPlainText(notice), hintsWidth),
          theme.danger,
        )
      : theme.paint(
          Ansi.clipVisible('✔ ${monitorPlainText(notice)}', hintsWidth),
          '${theme.bold}${theme.ok}',
        );
  if (buttonLabel != null) {
    final ButtonRowRender update = layoutButtonRow(
      buttons: <ButtonSpec>[
        ButtonSpec(
          id: updateHitId,
          label: buttonLabel,
          enabled: !updateChecking,
        ),
      ],
      width: updateWidth,
      indent: 0,
      theme: theme,
      hoveredId: hoveredId,
      pressedId: pressedId,
    );
    final int leftWidth = columns - updateWidth;
    footer = '${Ansi.padVisible(footer, leftWidth)}${update.row}';
    hitboxes.addAll(
      _buttonHits(update.spans, rows.length, colOffset: leftWidth),
    );
  }
  rows.add(footer);

  return padFrame(
    MonitorFrame(rows: rows, hitboxes: hitboxes),
    columns: columns,
    lines: lines,
  );
}

String _homeTitle(MonitorSnapshot snapshot, MonitorTheme theme, int columns) {
  final summary = snapshot.captureError != null
      ? 'Metrics unavailable'
      : snapshot.projectSummary ?? '${snapshot.instances.length} servers';
  final title = columns >= 40 ? 'MULTIPLEXOR' : 'MUX';
  return theme.paint(title, '${theme.bold}${theme.accent}') +
      theme.paint(' · ${monitorPlainText(summary)}', theme.text);
}

// Keep the software check discoverable when the stacked header no longer fits.
void _compactVersions(
  List<String> rows,
  List<MonitorHitbox> hits,
  MonitorSnapshot snapshot,
  MonitorTheme theme,
  int columns, {
  bool framed = false,
}) {
  const label = 'V Versions';
  final button = theme.paint(label, theme.bold + theme.accent);
  final int start;
  if (framed || hits.isNotEmpty) {
    const nav = 'W WORKSPACES · REMOTE · ';
    final prefix =
        columns >= 8 + 'MULTIPLEXOR'.length + nav.length + label.length
        ? nav
        : '';
    rows[0] = renderPanel(
      title: 'MULTIPLEXOR',
      badge: '$prefix$label',
      styledBadge: theme.paint(prefix, theme.muted) + button,
      content: const [],
      width: columns,
      theme: theme,
    ).first;
    hits
      ..clear()
      ..addAll(_headerActionHitboxes(rows, MonitorView.local));
    start = columns - label.length - 3;
  } else {
    start = columns - label.length - 1;
    final title = _homeTitle(snapshot, theme, columns);
    rows[0] =
        Ansi.padVisible(
          Ansi.ellipsize(title, start - 2, theme.glyphs.ellipsis),
          start,
        ) +
        button;
  }
  hits.add(
    MonitorHitbox(
      id: serverVersionsHitId,
      row: 0,
      colStart: start - 1,
      colEnd: start + label.length + 1,
      kind: MonitorHitKind.button,
    ),
  );
}

/// A scrolling view of the same focus targets as the full dashboard.
MonitorFrame _compactHome({
  required bool interactive,
  required MonitorSnapshot snapshot,
  required int selectedIndex,
  required Set<String> checked,
  required int columns,
  required int lines,
  required MonitorTheme theme,
  required String? hoveredId,
  required String? pressedId,
  required String? notice,
  required Map<String, String> pending,
}) {
  final targets = <String>[
    for (final name in snapshot.instances) '$serverHitPrefix$name',
  ];
  final instance = snapshot.instances.isEmpty
      ? null
      : snapshot.instances[selectedIndex.clamp(
          0,
          snapshot.instances.length - 1,
        )];
  final state = instance == null ? null : snapshot.latestFor(instance)?.state;
  final selected = '$serverHitPrefix$instance';
  final focus = targets.indexOf(selected);
  final count = lines - 3;
  final start = (focus - count ~/ 2).clamp(
    0,
    (targets.length - count).clamp(0, targets.length),
  );
  final rows = [_homeTitle(snapshot, theme, columns)];
  final hits = <MonitorHitbox>[];
  if (interactive && columns >= 38 && lines >= 10) {
    _compactVersions(rows, hits, snapshot, theme, columns);
  }
  for (final id in targets.skip(start).take(count)) {
    final name = id.substring(serverHitPrefix.length);
    final focused = id == selected;
    final marker = focused ? theme.glyphs.selector : ' ';
    final sample = snapshot.latestFor(name);
    final status =
        pending[name] ??
        (!snapshot.reachable(name)
            ? snapshot.machineFor(name)!.status
            : sample?.state == RuntimeState.stopped
            ? theme.glyphs.bulletOff
            : sample?.state.name ?? '…');
    final flag = checked.contains(name)
        ? '[x] '
        : snapshot.isPrimary(name)
        ? '* '
        : '';
    final title = '$flag${snapshot.displayNameFor(name)}';
    final detail = columns >= 40 && sample?.port != null
        ? '$status  ${sample!.port}'
        : status;
    final tag = monitorConsumerTag(snapshot.consumerFor(name), theme);
    final tail = columns >= 34 || pending.containsKey(name) ? ' $detail' : '';
    final width =
        columns - Ansi.visibleLength(tail) - Ansi.visibleLength(tag) - 3;
    final label =
        '${Ansi.padVisible(Ansi.clipVisible(title, width), width)} $tag$tail';
    hits.add(
      MonitorHitbox(
        id: id,
        row: rows.length,
        colStart: 0,
        colEnd: columns,
        kind: MonitorHitKind.serverRow,
      ),
    );
    rows.add(
      theme.surface(
        theme.paint(
          '$marker $label',
          focused || id == hoveredId ? theme.accent : theme.text,
        ),
        focused || id == hoveredId
            ? theme.selectionBar
            : rows.length.isOdd
            ? theme.listRow
            : theme.listRowAlternate,
      ),
    );
  }
  while (rows.length < lines - 2) {
    rows.add('');
  }
  if (columns >= 40) {
    final actions = layoutButtonRow(
      buttons: _keepLastChip(_homeActions(columns), columns),
      width: columns,
      theme: theme,
      hoveredId: hoveredId,
      pressedId: pressedId,
    );
    hits.addAll(_buttonHits(actions.spans, rows.length));
    rows.add(actions.row);
  } else {
    final labels = [
      'n New',
      'p Projects',
      columns >= 27 ? 'g Consoles' : 'g Logs',
    ];
    int col = 0;
    for (final (index, label) in labels.indexed) {
      hits.add(
        MonitorHitbox(
          id: _homeButtons[index].id,
          row: rows.length,
          colStart: col,
          colEnd: col + label.length,
          kind: MonitorHitKind.button,
        ),
      );
      col += label.length + 1;
    }
    rows.add(theme.paint(labels.join(' '), theme.accent));
  }
  rows.add(
    theme.paint(
      notice == null
          ? _footerHints(
              columns,
              snapshot.view,
              groupedLocal: true,
              showConsole: state != null && state != RuntimeState.stopped,
              hasChecked: checked.isNotEmpty,
            )
          : monitorPlainText(notice),
      theme.faint,
    ),
  );
  return padFrame(
    MonitorFrame(rows: rows, hitboxes: hits),
    columns: columns,
    lines: lines,
  );
}

/// How a frame of [lines] rows spends them: a three-row header panel or its
/// one-row title, the KPI strip or nothing, and one or two action bars.
typedef _FrameBudget = ({int headerRows, int kpiRows, int bars});

/// Gives the body the [need] rows its list and selected card want by
/// shedding chrome in order: the KPI strip, then the header's facts and
/// borders, then the workspace bar (whose card stays one `w` away). A
/// frame narrower than [_kpiMinColumns] never draws the strip.
_FrameBudget _planFrameBudget({
  required int lines,
  required int columns,
  required int need,
  required int bars,
  required bool keepWorkspace,
}) {
  int headerRows = _headerRows;
  int kpiRows = columns >= _kpiMinColumns ? _kpiRows : 0;
  int barRows = bars;
  int body() => lines - headerRows - kpiRows - barRows - _footerRows;
  if (body() < need) kpiRows = 0;
  if (body() < need) headerRows = 1;
  if (!keepWorkspace && body() < need && barRows > _barRows) barRows = _barRows;
  return (headerRows: headerRows, kpiRows: kpiRows, bars: barRows);
}

/// [buttons] trimmed to fit [width] while keeping the last chip, the MORE
/// card that reaches everything the bar had to leave out. Chips go from the
/// end of the row, just before it.
List<ButtonSpec> _keepLastChip(
  List<ButtonSpec> buttons,
  int width, {
  int indent = 1,
}) {
  int needed(List<ButtonSpec> row) => row.fold(
    indent - 1,
    (int sum, ButtonSpec button) =>
        sum + 1 + chipWidth(button, MonitorTheme.plain()),
  );

  final List<ButtonSpec> kept = List<ButtonSpec>.of(buttons);
  while (kept.length > 1 && needed(kept) > width) {
    kept.removeAt(kept.length - 2);
  }
  return kept;
}

List<ButtonSpec> _bulkButtons(MonitorSnapshot snapshot, Set<String> checked) {
  ButtonSpec button(
    String id,
    String shortcut,
    String label,
    InstanceBulkAction action, {
    bool danger = false,
  }) {
    final int count = checked
        .where(
          (String instance) =>
              !snapshot.pending.containsKey(instance) &&
              monitorBulkEligible(snapshot, instance, action),
        )
        .length;
    return ButtonSpec(
      id: id,
      label: count == 0 ? label : '$label $count',
      shortcut: shortcut,
      danger: danger,
      enabled: count > 0,
    );
  }

  return <ButtonSpec>[
    button(bulkStartHitId, 's', 'Start', InstanceBulkAction.start),
    button(bulkStopHitId, 'S', 'Stop', InstanceBulkAction.stop),
    button(bulkRestartHitId, 'R', 'Restart', InstanceBulkAction.restart),
    button(
      bulkDeleteHitId,
      'Del',
      'Delete',
      InstanceBulkAction.delete,
      danger: true,
    ),
    const ButtonSpec(id: bulkMoreHitId, label: 'More', shortcut: 'b'),
    const ButtonSpec(id: clearSelectionHitId, label: 'Clear', shortcut: 'x'),
  ];
}

/// Local inventory can arrive before metrics. Wait for a reading before
/// offering start or stop on the home screen.
List<ButtonSpec> _selectionButtons(
  MetricSample? latest, {
  required String? operationBlockReason,
  required bool busy,
  bool interactive = false,
  required bool remote,
  required bool groupedLocal,
}) {
  if (interactive) {
    final live = latest != null && latest.state != RuntimeState.stopped;
    final enabled = !busy && operationBlockReason == null;
    return [
      if (live)
        ButtonSpec(id: actConsoleHitId, label: 'CONSOLE', enabled: enabled),
      if (live) ButtonSpec(id: actStopHitId, label: 'STOP', enabled: enabled),
      if (busy)
        _detailButton
      else
        const ButtonSpec(id: actMoreHitId, label: 'ACTIONS'),
    ];
  }
  if (busy) {
    final live = latest != null && latest.state != RuntimeState.stopped;
    return [
      for (final button in live ? _blockedLiveButtons : _stoppedButtons)
        if (button.id == actMoreHitId)
          ButtonSpec(id: button.id, label: button.label, enabled: false)
        else
          button,
    ];
  }
  if (groupedLocal && latest == null) return const [_detailButton, _moreButton];
  final RuntimeState? state = latest?.state;
  final bool live = state != null && state != RuntimeState.stopped;
  if (operationBlockReason != null) {
    return live
        ? (remote ? _blockedRemoteLiveButtons : _blockedLiveButtons)
        : _stoppedButtons;
  }
  if (live && groupedLocal) return _homeLiveButtons;
  return live ? (remote ? _remoteLiveButtons : _liveButtons) : _stoppedButtons;
}

/// The hitboxes for one laid-out button row, drawn on frame row [row].
List<MonitorHitbox> _buttonHits(
  List<ButtonSpan> spans,
  int row, {
  int colOffset = 0,
}) => <MonitorHitbox>[
  for (final ButtonSpan span in spans)
    MonitorHitbox(
      id: span.id,
      kind: MonitorHitKind.button,
      row: row,
      colStart: span.colStart + colOffset,
      colEnd: span.colEnd + colOffset,
    ),
];

/// Keep the compact dashboard usable without a row of every shortcut.
/// Reserve Quit first and drop whole hints as the terminal narrows.
String _footerHints(
  int columns,
  MonitorView view, {
  bool hasChecked = false,
  bool groupedLocal = false,
  required bool showConsole,
}) {
  final compact = columns < 60;
  final check = groupedLocal ? 'v check' : 'Space check';
  final hints = hasChecked
      ? [
          compact ? 'b actions' : 'b selected actions',
          'x clear',
          check,
          'a all',
        ]
      : [
          compact ? '↵ open' : '[enter] open',
          compact ? 'w more' : 'w workspace',
          if (groupedLocal && showConsole) 'O console',
          if (!compact) 'd detail',
          check,
          if (groupedLocal) 'Space primary',
          if (view == MonitorView.remote) 'c connection' else 'g consoles',
        ];
  const quit = 'q quit';
  const gap = ' · ';
  var remaining = columns - quit.length;
  final shown = <String>[];
  for (final hint in hints) {
    final width = Ansi.visibleLength(hint) + gap.length;
    if (width > remaining) continue;
    remaining -= width;
    shown.add(hint);
  }
  return [...shown, quit].join(gap);
}

/// The header panel: brand wordmark, spinner/consumer/clock badge, and one
/// faint workspace-facts row.
///
/// The fleet roll-up that used to sit here — up/down, players, average TPS —
/// is the KPI strip's job now. Saying it twice, one row apart, spent a row
/// of the body on a repetition.
List<String> _headerPanel({
  required MonitorSnapshot snapshot,
  required int instances,
  required int frame,
  required int columns,
  required MonitorTheme theme,
  required Duration range,
  required DateTime now,
  String? hoveredId,
  String? pressedId,
}) {
  final DateTime local = now.toLocal();
  final String clock =
      '${local.hour.toString().padLeft(2, '0')}:'
      '${local.minute.toString().padLeft(2, '0')}';

  final String facts = snapshot.captureError != null
      ? 'METRICS ${snapshot.lastSuccessfulCapture == null ? 'UNAVAILABLE' : 'STALE'} · retrying automatically · ${monitorPlainText(snapshot.captureError!)}'
      : snapshot.groupedLocal && snapshot.projectSummary != null
      ? '${monitorPlainText(snapshot.projectSummary!)} · $instances ${instances == 1 ? 'server' : 'servers'} · ${rangeLabel(range)}'
      : 'VIEW ${snapshot.view.name.toUpperCase()} · '
            '${snapshot.groupedLocal ? 'ALL PROFILES' : 'ACTIVE ${snapshot.activeInstance == null ? 'none' : snapshot.displayNameFor(snapshot.activeInstance!)}'} · '
            'RANGE ${rangeLabel(range)} · '
            '$instances SERVERS';

  final AppTab other = snapshot.view == MonitorView.local
      ? AppTab.remote
      : AppTab.local;
  final String switchLabel = other.label.toUpperCase();
  final String switchTone = pressedId == other.hitId
      ? '${theme.bold}${theme.textStrong}'
      : hoveredId == other.hitId
      ? '${theme.bold}${theme.accent}'
      : theme.faint;
  const String workspaceLabel = 'W WORKSPACES';
  final String workspaceTone = pressedId == workspaceMenuHitId
      ? '${theme.bold}${theme.textStrong}'
      : hoveredId == workspaceMenuHitId
      ? '${theme.bold}${theme.accent}'
      : theme.faint;
  final String spinner = monitorSpinner(theme, frame);
  final int badgeBudget = columns - 8 - 'MULTIPLEXOR'.length;
  final int fixedBadgeWidth = Ansi.visibleLength(
    '$spinner  · $workspaceLabel · $switchLabel · $clock',
  );
  final int providerBudget = badgeBudget - fixedBadgeWidth;
  final String provider = Ansi.clipVisible(
    snapshot.groupedLocal ? 'Local' : monitorPlainText(snapshot.consumerName),
    providerBudget < 0 ? 0 : providerBudget,
  );
  final String badgePrefix =
      '$spinner '
      '$provider · ';
  final String badgeSuffix = ' · $clock';
  final String badge = '$badgePrefix$workspaceLabel · $switchLabel$badgeSuffix';

  return renderPanel(
    title: 'MULTIPLEXOR',
    styledTitle: theme.paint('MULTIPLEXOR', '${theme.bold}${theme.accent}'),
    badge: badge,
    styledBadge:
        '${theme.paint(badgePrefix, theme.faint)}'
        '${theme.paint(workspaceLabel, workspaceTone)}'
        '${theme.paint(' · ', theme.faint)}'
        '${theme.paint(switchLabel, switchTone)}'
        '${theme.paint(badgeSuffix, theme.faint)}',
    content: <String>[
      theme.paint(
        facts,
        snapshot.captureError == null ? theme.faint : theme.accent,
      ),
    ],
    width: columns,
    theme: theme,
  );
}

/// Provider text gives up space before either action. Locate the final label
/// so a provider name containing the same words cannot steal its hitbox.
List<MonitorHitbox> _headerActionHitboxes(
  List<String> header,
  MonitorView view,
) {
  if (header.isEmpty) {
    return const <MonitorHitbox>[];
  }
  final String row = Ansi.strip(header.first);
  final AppTab other = view == MonitorView.local ? AppTab.remote : AppTab.local;
  final List<MonitorHitbox> hitboxes = <MonitorHitbox>[];
  for (final (String id, String label) in <(String, String)>[
    (workspaceMenuHitId, 'W WORKSPACES'),
    (other.hitId, other.label.toUpperCase()),
  ]) {
    final int start = row.lastIndexOf(label);
    if (start < 0) continue;
    hitboxes.add(
      MonitorHitbox(
        id: id,
        kind: MonitorHitKind.button,
        row: 0,
        colStart: start,
        colEnd: start + label.length,
      ),
    );
  }
  return hitboxes;
}

int _minInt(int left, int right) => left < right ? left : right;
