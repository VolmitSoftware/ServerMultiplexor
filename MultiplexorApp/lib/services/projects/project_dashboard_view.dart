import 'dart:math' as math;

import '../../utils/charts/meter.dart';
import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/button.dart';
import '../../utils/terminal/char_width.dart';
import '../../utils/terminal/control_bar.dart';
import '../../utils/terminal/space.dart';
import '../../utils/terminal/panel.dart';
import '../../utils/terminal/theme.dart';
import '../app_header.dart';
import 'project_build_limits.dart';
import 'project_dashboard_model.dart';
import 'project_dashboard_sources.dart';
import 'project_dashboard_tree.dart';

/// How the lines pinned above a target's output read.
enum ProjectSummaryTone { failure, warning, note }

typedef ProjectOutputSummary = ({
  String title,
  List<String> lines,
  ProjectSummaryTone tone,
});

/// The note above the output of a single-target project that builds from
/// somewhere other than its working tree.
ProjectOutputSummary? projectSourceSummary(ProjectDashboardSource? source) =>
    source == null
    ? null
    : (
        title: 'source: ${source.label}',
        lines: <String>[?source.warning],
        tone: source.warning == null
            ? ProjectSummaryTone.note
            : ProjectSummaryTone.warning,
      );

/// Zero-based screen bounds and scroll position of the bottom log.
/// Capacity excludes the header, divider and any pinned diagnostics.
typedef ProjectLogView = ({int top, int bottom, int capacity, int offset});

class ProjectDashboardFrame {
  const ProjectDashboardFrame({
    required this.lines,
    required this.targetRows,
    this.selectAllRow,
    this.logView,
    this.checkboxes = const <int, ButtonSpan>{},
    this.disclosures = const <int, ButtonSpan>{},
    this.buttons = const <int, List<ButtonSpan>>{},
  });

  final List<String> lines;
  final Map<int, int> targetRows;
  final int? selectAllRow;
  final ProjectLogView? logView;
  final Map<int, ButtonSpan> checkboxes;
  final Map<int, ButtonSpan> disclosures;
  final Map<int, List<ButtonSpan>> buttons;
}

/// Opens the [projectViewItems] dropdown.
const String projectViewButton = 'view';

/// What a pointer is over in a [ProjectDashboardFrame], besides its buttons.
String projectCheckboxHover(String key) => 'check:$key';
String projectToggleHover(String key) => 'toggle:$key';
String projectRowHover(String key) => 'row:$key';

/// A chip that does what [key] does, which is also its id.
ButtonSpec _key(
  String key,
  String label, {
  bool enabled = true,
  bool menu = false,
  bool? on,
}) => ButtonSpec(
  id: key,
  label: label,
  shortcut: key,
  enabled: enabled,
  menu: menu,
  on: on,
);

/// A shaded section with [lead] and [chips] at the end of its title line,
/// and where the chips landed. A long title gives way to them.
({List<String> lines, List<ButtonSpan> spans}) _chipSection({
  required String title,
  required String lead,
  required ButtonRowRender chips,
  required List<String> content,
  required int width,
  required MonitorTheme theme,
  PanelEmphasis emphasis = PanelEmphasis.normal,
}) {
  final String badge = '${theme.paint(lead, theme.muted)}${chips.row}';
  final int badgeWidth = Ansi.visibleLength(badge);
  final List<String> lines = renderSection(
    title: Ansi.ellipsize(
      title,
      math.max(1, width - 8 - badgeWidth),
      theme.glyphs.ellipsis,
    ),
    badge: Ansi.strip(badge),
    styledBadge: badge,
    content: content,
    shaded: true,
    width: width,
    theme: theme,
    emphasis: emphasis,
  );
  final String line = Ansi.strip(lines.first);
  final int at = line.lastIndexOf(Ansi.strip(chips.row));
  return (
    lines: lines,
    spans: chips.spans.isEmpty || at < 0
        ? const <ButtonSpan>[]
        : shiftSpans(chips.spans, Ansi.visibleLength(line.substring(0, at))),
  );
}

const int _stateWidth = 11;
const int _timeWidth = 8;

String _fit(String text, int size) => Ansi.padVisible(
  Ansi.clipVisible(text, math.max(0, size)),
  math.max(0, size),
);

/// Green means Gradle built it in the current build; an older result keeps
/// its word but loses the colour, and failures stay red at any age.
String _stateTone(MonitorTheme theme, String state, {required bool current}) =>
    switch (state.split(' ').first) {
      'failed' || 'blocked' || 'interrupted' => theme.danger,
      'running' || 'preparing' || 'delivering' => theme.accent,
      'queued' || 'paused' || 'undelivered' => theme.warn,
      'built' => current ? theme.ok : theme.muted,
      'reused' => current ? theme.info : theme.muted,
      _ => theme.muted,
    };

/// The lines between the run header and the limits: a progress bar with what
/// is queued, then one line per target Gradle is working on. At most [room]
/// lines, and none while nothing is building or waiting.
List<String> _activity(
  List<Map<String, Object?>> runs,
  MonitorTheme theme,
  DateTime now,
  int width,
  int room,
) {
  List<Map<String, Object?>> live = runs
      .where(
        (Map<String, Object?> run) => const <String>{
          'queued',
          'preparing',
          'running',
        }.contains(run['status']),
      )
      .toList(growable: false);
  if (live.isEmpty || room <= 0) return <String>[];
  List<Map<String, Object?>> building = live
      .where((Map<String, Object?> run) => run['status'] != 'queued')
      .toList(growable: false);
  List<Map<String, Object?>> jobs = <Map<String, Object?>>[
    for (Map<String, Object?> run in building) ...projectMaps(run['jobs']),
  ];
  ProjectRunTally tally = ProjectRunTally.of(jobs);
  List<String> queued = <String>[
    for (Map<String, Object?> job in jobs)
      if (job['status'] == 'queued') projectText(job['key']),
  ];
  int waitingRuns = live.length - building.length;
  int waitingTargets = live
      .where((Map<String, Object?> run) => run['status'] == 'queued')
      .fold(
        0,
        (int total, Map<String, Object?> run) =>
            total + projectMaps(run['jobs']).length,
      );
  String waiting = <String>[
    if (queued.isNotEmpty)
      'queued: ${queued.take(2).join(', ')}'
          '${queued.length > 2 ? ' +${queued.length - 2}' : ''}',
    if (waitingRuns > 0)
      '${waitingRuns == 1 ? '1 run' : '$waitingRuns runs'} waiting '
          '($waitingTargets ${waitingTargets == 1 ? 'target' : 'targets'})',
  ].join('; ');
  int cells = math.min(24, math.max(8, width ~/ 5));
  ({String ink, String track}) bar = meterFillGlyphs(
    fraction: tally.total == 0 ? 0 : tally.done / tally.total,
    cells: cells,
    glyphs: theme.glyphs,
  );
  List<String> lines = <String>[
    if (tally.total == 0 && waiting.isNotEmpty) waiting,
    if (tally.total > 0)
      '[${theme.paint(bar.ink, theme.accent)}'
          '${theme.paint(bar.track, theme.faint)}]'
          ' ${tally.done}/${tally.total}'
          '${waiting.isEmpty ? '' : '  $waiting'}',
  ];
  Map<String, String> names = <String, String>{
    for (Map<String, Object?> run in building)
      for (Map<String, Object?> project in projectMaps(run['projects']))
        projectText(project['id']): projectText(
          project['name'] ?? project['id'],
        ),
  };
  int nameWidth = math.min(30, math.max(12, width ~/ 3));
  for (Map<String, Object?> job in jobs) {
    String state = projectJobState(job);
    if (!const <String>{
      'preparing',
      'running',
      'paused',
      'delivering',
    }.contains(state)) {
      continue;
    }
    if (lines.length == room) break;
    String project = projectText(job['project']);
    ProjectDashboardRow row = ProjectDashboardRow(
      project: project,
      target: projectText(job['target']),
      name: names[project] ?? project,
      job: job,
      registered: false,
      current: true,
    );
    String elapsed = row.elapsed(now);
    lines.add(
      '${theme.paint(_fit(state, _stateWidth), _stateTone(theme, state, current: true))}'
      '${_fit('${row.name} ${row.target}', nameWidth)} '
      '${_fit(row.task, width - _stateWidth - nameWidth - elapsed.length - 2)}'
      ' $elapsed',
    );
  }
  return lines;
}

ProjectDashboardFrame renderProjectDashboard({
  required int columns,
  required int lines,
  required List<ProjectDashboardNode> nodes,
  required Set<String> checked,
  required ProjectBuildLimits limits,
  required int selected,
  required Map<String, Object?>? run,
  required List<String> logs,
  required String notice,
  required bool stale,
  required MonitorTheme theme,
  required DateTime now,
  List<Map<String, Object?>> runs = const <Map<String, Object?>>[],
  Map<String, ProjectDashboardSource> sources =
      const <String, ProjectDashboardSource>{},
  Map<String, Object?> allocation = const {},
  bool reuse = false,
  bool skipTests = false,
  SpaceBackground? space,
  bool tabs = false,
  String? hovered,
  String? pressedButton,
  String? pressedDisclosure,
  bool showOutput = true,
  bool fullLog = false,
  int logOffset = 0,
  bool pinnedRun = false,
  bool failure = false,
  ProjectOutputSummary? summary,
}) {
  int width = math.max(1, columns);
  int height = math.max(1, lines);
  final spacious = theme.panel.isNotEmpty && height >= 20 && width >= 48;
  // The header sits where the monitor has it. Sections keep two columns of
  // their own, so the text in them lines up with it.
  final int inset = width < 40
      ? 0
      : width < 104
      ? 2
      : 3;
  final int margin = math.max(0, inset - 2);
  final int room = width - 2 * inset;
  final gutter = ' ' * inset;
  final edge = ' ' * margin;
  Map<int, int> hitRows = <int, int>{};
  int? selectAllRow;
  ProjectLogView? logView;
  Map<int, List<ButtonSpan>> buttons = <int, List<ButtonSpan>>{};
  final List<ProjectDashboardRow> allRows = <ProjectDashboardRow>[
    for (final ProjectDashboardNode node in nodes)
      if (node.depth == 0) ...node.targets,
  ];
  final int queuedCount = allRows
      .where((row) => row.displayStatus == 'queued')
      .length;
  final int runningCount =
      allRows.where((row) => row.active).length - queuedCount;
  final int cancelledCount = allRows
      .where((row) => row.status == 'cancelled')
      .length;
  final int failedCount =
      allRows
          .where((row) => projectUnfinishedStates.contains(row.status))
          .length -
      cancelledCount;
  final AppHeader header = renderAppHeader(
    active: AppTab.projects,
    width: room,
    tall: height >= 30,
    theme: theme,
    tabs: tabs,
    summary: <String>[
      if (runningCount > 0) '$runningCount running',
      if (queuedCount > 0) '$queuedCount queued',
      if (failedCount > 0) '$failedCount failed',
      if (cancelledCount > 0) '$cancelledCount cancelled',
    ].join(' · '),
    controls: <ButtonSpec>[
      if (!fullLog && nodes.isNotEmpty)
        const ButtonSpec(id: projectViewButton, label: 'View', menu: true),
      if (!fullLog && space != null && NebulaLayer.supported(theme))
        const ButtonSpec(id: SpaceBackground.id, label: 'Space', menu: true),
    ],
    hoveredId: hovered,
    pressedId: pressedButton,
  );
  List<String> frame = <String>[
    for (final String row in header.rows) '$gutter$row',
  ];
  for (int y = 0; y < header.rows.length; y++) {
    buttons[y] = shiftSpans(header.spans, inset);
  }
  // Adds a row of chips level with the text.
  void addChips(ButtonRowRender chips, {String text = ''}) {
    buttons[frame.length] = shiftSpans(chips.spans, inset);
    frame.add('$gutter${chips.row}$text');
  }

  void addHints(List<(String, String)> keys) {
    final ButtonRowRender hints = layoutHints(
      hints: <KeyHint>[
        for (final (String key, String label) in keys) (key, label, key),
      ],
      width: inset + room,
      theme: theme,
      hotId: hovered ?? pressedButton,
      indent: inset,
    );
    buttons[frame.length] = hints.spans;
    frame.add(hints.row);
  }

  ButtonRowRender chipRow(List<ButtonSpec> chips, [int? width]) => layoutChips(
    buttons: chips,
    width: width ?? room,
    theme: theme,
    hoveredId: hovered,
    pressedId: pressedButton,
  );
  Map<int, ButtonSpan> checkboxes = <int, ButtonSpan>{};
  Map<int, ButtonSpan> disclosures = <int, ButtonSpan>{};
  bool activeRun(Map<String, Object?> run) => const {
    'running',
    'queued',
    'preparing',
    'delivering',
  }.contains(run['status']);
  final active = runs.any(activeRun) || (run != null && activeRun(run));
  final showCapacity =
      !pinnedRun &&
      allocation['running'] is int &&
      (active || allocation['running'] != 0 || allocation['reason'] != null);
  String capacityLine() {
    final waiting = allocation['waiting'];
    final reasons = waiting is Map<String, Object?>
        ? waiting.entries
              .where((entry) => entry.value != 0)
              .map((entry) => '${entry.value} ${projectText(entry.key)}')
              .join(', ')
        : '';
    final Object? paused = allocation['paused'];
    final int used = allocation['coresUsed'] as int? ?? 0;
    final int budget = allocation['cores'] as int? ?? 0;
    // A lone build may hold more cores than are free for builds.
    final String cores = used > budget
        ? '$used cores'
        : '$used of $budget cores';
    return <String>[
      if (allocation['reason'] case final Object reason) projectText(reason),
      allocation['running'] == 1
          ? '1 target open'
          : '${allocation['running']} targets open',
      if (paused is List<Object?> && paused.isNotEmpty)
        '${paused.length} paused',
      cores,
      if (reasons.isNotEmpty) reasons,
    ].join(' · ');
  }

  // Adds the build log and records where it scrolls.
  void addLog({
    required int height,
    required ProjectOutputSummary? summary,
    required List<ButtonSpec> chips,
  }) {
    final log = _logSection(
      logs: logs,
      summary: summary,
      node: nodes.isEmpty ? null : nodes[selected],
      width: width - 2 * margin,
      height: height,
      offset: logOffset,
      theme: theme,
      chips: (int width) => chipRow(chips, width),
    );
    logView = (
      top: frame.length,
      bottom: frame.length + log.lines.length - 1,
      capacity: log.capacity,
      offset: log.offset,
    );
    buttons[frame.length] = shiftSpans(log.spans, margin);
    frame.addAll(log.lines.map((String line) => '$edge$line'));
  }

  void addNotice() {
    if (failure && notice.isNotEmpty) {
      final ButtonRowRender chip = chipRow(<ButtonSpec>[_key('f', 'Details')]);
      addChips(chip, text: '  ${theme.paint(notice, theme.danger)}');
    } else {
      frame.add(
        theme.paint(
          '$gutter${stale ? 'STALE: ' : ''}$notice',
          stale ? theme.warn : theme.muted,
        ),
      );
    }
  }

  if (fullLog) {
    addLog(
      height: math.max(3, height - frame.length - 2),
      summary: null,
      chips: <ButtonSpec>[_key('Esc', 'Close')],
    );
    addNotice();
    addHints(const <(String, String)>[
      ('PgUp', 'Older'),
      ('PgDn', 'Newer'),
      ('Home', 'Start'),
      ('End', 'Latest'),
    ]);
  } else if (width < 40 || height < 12) {
    void addText(String text) => frame.addAll(
      _wrapWords(text, room).map((String line) => '$gutter$line'),
    );
    addChips(
      chipRow(<ButtonSpec>[_key('q', 'Back'), _key('m', 'More', menu: true)]),
    );
    if (showCapacity) addText(capacityLine());
    if (nodes.isNotEmpty) {
      final node = nodes[selected];
      frame.add('$gutter${node.displayLabel} · ${node.status}');
      addText(node.detail);
      (node.target?.allocationDetails ?? const <String>[]).forEach(addText);
    }
    if (notice.isNotEmpty) addText(notice);
  } else {
    if (run != null && (pinnedRun || activeRun(run))) {
      String timing = projectRunTiming(run, now);
      if (timing.endsWith(' -')) timing = '';
      String built = projectRunSources(run);
      String identity =
          '${pinnedRun ? 'HISTORY ' : ''}'
          '${projectRunStatus(run).toUpperCase()}  '
          '${projectRunOutcome(run)} / ${projectRunProjects(run)}'
          '${built.isEmpty ? '' : ' / $built'}'
          '${run['changed'] == true ? ' / reuse on' : ''}';
      final runLabel = '${_fit(identity, room - timing.length - 2)}  $timing';
      frame.add(
        theme.paint('$gutter$runLabel', '${theme.bold}${theme.textStrong}'),
      );
    }
    // Leave space for the project list and its log on short terminals.
    frame.addAll(
      pinnedRun
          ? const <String>[]
          : _activity(
              runs,
              theme,
              now,
              room,
              ((height - 12) ~/ 3).clamp(0, 6),
            ).map((line) => '$gutter$line'),
    );
    if (showCapacity) {
      frame.add(
        gutter +
            theme.paint(
              Ansi.ellipsize(capacityLine(), room, theme.glyphs.ellipsis),
              theme.muted,
            ),
      );
    }
    if (!limits.auto || limits.hasCeilings) {
      final String policy = <String>[
        if (limits.mode != ProjectMode.auto) limits.mode.name.toUpperCase(),
        if (limits.auto) 'auto',
        if (limits.hasCeilings)
          '${limits.jobsLabel}  ${limits.memoryMiB} MiB  ${limits.workersLabel}',
      ].join('  ');
      addChips(
        chipRow(<ButtonSpec>[_key('p', 'Limits')]),
        text: '  ${theme.paint(policy, theme.muted)}',
      );
    }
    int? gapRow;
    if (spacious && height >= 26) {
      gapRow = frame.length;
      frame.add('');
    }
    int bodyHeight = height - frame.length - (spacious ? 5 : 3);
    final projectCount = nodes.where((n) => n.depth == 0).length;
    final branches = nodes.where((n) => n.isProject).length;
    final gaps = math.max(0, projectCount - 1);
    // The top edge of a tall toggle already separates its project.
    final singleGaps = nodes
        .skip(1)
        .where((n) => n.depth == 0 && !n.isBranch)
        .length;
    final preferredRows =
        nodes.length + (spacious ? singleGaps + branches * 2 : 0);
    // Give the tree the gap above it when one more row lets every project
    // use a full-height button.
    if (gapRow != null && !showOutput && preferredRows == bodyHeight - 2) {
      frame.removeAt(gapRow);
      bodyHeight++;
    }
    // Both sections span the terminal. Give a short tree's spare rows to
    // the log, keeping at least two project rows when the tree is long.
    final outputShown =
        showOutput && bodyHeight >= 8 && (summary != null || logs.isNotEmpty);
    int tableHeight = bodyHeight;
    if (outputShown) {
      final preferred = math.max(4, preferredRows + 3 + (spacious ? 1 : 0));
      tableHeight = math.min(
        preferred,
        math.max(5, (bodyHeight * 0.65).floor()),
      );
      // Keep the whole list or its project spacers if the log can still
      // show four lines. Never resize the list as new output arrives.
      for (final rows in [nodes.length, if (spacious) nodes.length + gaps]) {
        if (rows + 3 <= bodyHeight - 6) {
          tableHeight = math.max(tableHeight, rows + 3);
        }
      }
    }
    int capacity = tableHeight - 3;
    // Spend spare space between projects, keeping every child on a single
    // line. A full tree keeps its original viewport and pinned ancestors.
    final separate = spacious && nodes.length + gaps <= capacity;
    final tall = spacious && preferredRows <= capacity;
    final used = tall ? preferredRows : nodes.length + (separate ? gaps : 0);
    final rich = theme.panel.isNotEmpty;
    final checkboxOffset = rich ? 6 : 4;
    List<int> visible = projectTreeViewport(nodes, selected, capacity);
    // A top-level row names the source its project builds from when that is
    // not the working tree.
    ProjectDashboardSource? sourceOf(ProjectDashboardNode node) =>
        node.depth == 0 ? sources[node.project] : null;
    String nodeLabel(ProjectDashboardNode node) {
      String tag = sourceOf(node)?.tag ?? '';
      return '${node.isBranch ? '${node.displayLabel} (${node.targets.length})' : node.displayLabel}'
          '${tag.isEmpty ? '' : '  $tag'}';
    }

    int naturalIdentityWidth = 11;
    for (int index in visible) {
      ProjectDashboardNode node = nodes[index];
      String label = nodeLabel(node);
      naturalIdentityWidth = math.max(
        naturalIdentityWidth,
        checkboxOffset + 4 + node.depth * 3 + Ansi.visibleLength(label),
      );
    }
    final showState = nodes.any((node) => node.status != 'not built');
    final showDetail =
        width >= 100 && nodes.any((node) => node.detail.isNotEmpty);
    final showTime =
        width >= 68 &&
        nodes.any(
          (node) => node.target != null && node.target!.time(now) != '-',
        );
    int identityWidth = showDetail
        ? math.min(naturalIdentityWidth + 1, room ~/ 2)
        : room - (_stateWidth + 1) - (showTime ? _timeWidth + 1 : 0);
    int detailWidth =
        room -
        identityWidth -
        _stateWidth -
        (showTime ? _timeWidth + 1 : 0) -
        2;
    Set<String> buildableKeys = allRows
        .where((ProjectDashboardRow row) => row.registered)
        .map((ProjectDashboardRow row) => row.key)
        .toSet();
    int buildable = buildableKeys.length;
    int checkedCount = buildableKeys.where(checked.contains).length;
    String allCheckbox = buildable == 0
        ? ' - '
        : checkedCount == 0
        ? '[ ]'
        : checkedCount == buildable
        ? '[X]'
        : '[-]';
    final tableGap = spacious && capacity >= 3 && capacity > used;
    int headerRow = frame.length + (tableGap ? 2 : 1);
    selectAllRow = buildable == 0 ? null : headerRow;
    if (buildable > 0) {
      checkboxes[headerRow] = ButtonSpan(
        id: 'all',
        colStart: inset + checkboxOffset,
        colEnd: inset + checkboxOffset + 3,
      );
    }
    // A box under the pointer brightens.
    String checkbox(String key, String mark) =>
        hovered == projectCheckboxHover(key)
        ? theme.paint(mark, '${theme.bold}${theme.accent}')
        : mark;
    List<String> table = <String>[
      theme.paint(
        '${_fit('${' ' * checkboxOffset}${checkbox('all', allCheckbox)} ALL', identityWidth)} '
        '${_fit(showState ? 'STATE' : '', _stateWidth)}'
        '${showTime ? ' ${_fit('TIME', _timeWidth)}' : ''}'
        '${showDetail ? ' DETAIL' : ''}',
        theme.muted,
      ),
    ];
    if (tableGap) table.insert(0, '');
    for (int index in visible) {
      ProjectDashboardNode node = nodes[index];
      ProjectDashboardRow? row = node.target;
      String branch = node.treePrefix(ascii: theme.glyphs.isAscii);
      final stride = tall && node.isProject ? 3 : 1;
      final spacer = separate && index > 0 && node.depth == 0 && stride == 1;
      if (spacer) table.add('');
      final marker = index == selected ? '>' : ' ';
      final indent = Ansi.visibleLength(branch);
      final checkboxColumn = inset + indent + checkboxOffset;
      final disclosureColumn = inset + indent + (rich ? 0 : 1);
      final toggle = node.isBranch
          ? renderTreeToggle(
              expanded: node.expanded,
              pressed: node.key == pressedDisclosure,
              tall: stride == 3,
              theme: theme,
            )
          : null;
      if (toggle != null && hovered == projectToggleHover(node.key)) {
        for (int i = 0; i < toggle.length; i++) {
          toggle[i] = theme.surface(toggle[i], theme.selectionBar);
        }
      }
      final prefix = rich
          ? '$branch${toggle?[stride ~/ 2] ?? '     '} '
          : toggle == null
          ? '$marker $branch  '
          : '$marker$branch${toggle.single}';
      String label = nodeLabel(node);
      ProjectDashboardSource? source = sourceOf(node);
      if (source?.warning != null) {
        int cut = label.lastIndexOf(source!.tag);
        label =
            '${label.substring(0, cut)}${theme.paint(source.tag, theme.warn)}';
      }
      String identity =
          '$prefix${checkbox(node.key, node.checkbox(checked))} $label';
      String state = showState ? node.status : '';
      final activeTargets = node.targets
          .where((target) => target.active)
          .length;
      if (node.isBranch &&
          activeTargets > 0 &&
          const {
            'running',
            'paused',
            'queued',
            'delivering',
            'preparing',
          }.contains(state)) {
        final done = node.targets
            .where((target) => target.current && !target.active)
            .length;
        final suffix = '$done/${done + activeTargets}';
        if (state.length + suffix.length + 1 <= _stateWidth) {
          state = '$state $suffix';
        }
      }
      String tone = _stateTone(theme, state, current: node.current);
      final elapsed = row?.time(now);
      String rest =
          '${showTime ? ' ${_fit(elapsed == null || elapsed == '-' ? '' : elapsed, _timeWidth)}' : ''}'
          '${showDetail ? ' ${_fit(node.detail, detailWidth)}' : ''}';
      // A warning tone cut short by the column must not run on.
      String lead =
          '${_fit(identity, identityWidth)}'
          '${source?.warning == null ? '' : theme.reset}';
      String weight = index == selected || hovered == projectRowHover(node.key)
          ? '${theme.bold}${theme.textStrong}'
          : node.isBranch
          ? theme.bold
          : '';
      // The toggle ends its own colour, which would end the weight with it.
      final String named = weight.isEmpty
          ? lead
          : theme.paint(
              lead.replaceAll(theme.reset, '${theme.reset}$weight'),
              weight,
            );
      final target =
          '$named '
          '${theme.paint(_fit(state, _stateWidth), tone)}'
          '${rest.isEmpty ? '' : theme.paint(rest, theme.muted)}';
      final firstRow = frame.length + 1 + table.length;
      final background = index == selected
          ? theme.selectionBar
          : index.isOdd
          ? theme.listRowAlternate
          : '';
      for (int i = 0; i < stride; i++) {
        final screenRow = firstRow + i;
        final line = i == stride ~/ 2 ? target : toggle![i];
        hitRows[screenRow] = index;
        table.add(theme.surface(_fit(line, room), background));
        if (toggle != null) {
          disclosures[screenRow] = ButtonSpan(
            id: node.key,
            colStart: disclosureColumn,
            colEnd: disclosureColumn + Ansi.visibleLength(toggle[i]),
          );
        }
      }
      // A short tree can use the spacer above a compact project button as
      // extra click area, without extending the neighboring checkbox.
      if (spacer && toggle != null) {
        hitRows[firstRow - 1] = index;
        disclosures[firstRow - 1] = disclosures[firstRow]!;
      }
      if (node.buildKeys.isNotEmpty) {
        checkboxes[firstRow + stride ~/ 2] = ButtonSpan(
          id: node.key,
          colStart: checkboxColumn,
          colEnd: checkboxColumn + 3,
        );
      }
    }
    if (nodes.isEmpty) {
      table = <String>['', theme.paint('No projects', theme.muted)];
    }
    while (table.length < tableHeight - 2) {
      table.add('');
    }
    final String title =
        'PROJECTS / ${allRows.length} '
        '${allRows.length == 1 ? 'TARGET' : 'TARGETS'}';
    final String count = checkedCount == 0 ? '' : '$checkedCount checked  ';
    final List<ButtonSpec> switches = <ButtonSpec>[
      _key('u', 'Reuse', on: reuse),
      _key('T', 'Tests', on: !skipTests),
    ];
    // The switches always show. The count and its Clear need more room.
    final int titleRoom = room - title.length - 4;
    final ButtonSpec clear = _key('x', 'Clear');
    final bool counted =
        checkedCount > 0 &&
        <ButtonSpec>[clear, ...switches].fold<int>(
              count.length - 1,
              (int sum, ButtonSpec chip) => sum + 1 + chipWidth(chip, theme),
            ) <=
            titleRoom;
    final section = _chipSection(
      title: title,
      lead: counted ? count : '',
      chips: chipRow(<ButtonSpec>[
        if (counted) clear,
        ...switches,
      ], math.max(titleRoom, 20)),
      content: table,
      width: width - 2 * margin,
      theme: theme,
      emphasis: PanelEmphasis.active,
    );
    buttons[frame.length] = shiftSpans(section.spans, margin);
    frame.addAll(section.lines.map((String line) => '$edge$line'));
    if (outputShown) {
      addLog(
        height: bodyHeight - tableHeight,
        summary: summary,
        chips: <ButtonSpec>[
          if (nodes.isNotEmpty &&
              (nodes[selected].target?.logPath.isNotEmpty ?? false))
            _key('l', 'Full log'),
          _key('t', 'Hide'),
        ],
      );
    }
    layoutControls(
      left: <Control>[
        (ControlTone.go, _key('b', 'Build', enabled: buildable > 0)),
        // Shown only when they can act, so a fresh workspace keeps its
        // setup buttons in view.
        if (allRows.any((ProjectDashboardRow row) => row.deliverable))
          (ControlTone.plain, _key('d', 'Deliver')),
        if (failedCount + cancelledCount > 0)
          (
            ControlTone.caution,
            _key('r', failedCount > 0 ? 'Rebuild failed' : 'Rebuild cancelled'),
          ),
        if (allRows.isEmpty) ...<Control>[
          (ControlTone.plain, _key('i', 'Convert')),
          (ControlTone.plain, _key('s', 'Scan')),
        ],
      ],
      right: <Control>[(ControlTone.plain, _key('m', 'More', menu: true))],
      width: room,
      theme: theme,
      tall: spacious,
      hoveredId: hovered,
      pressedId: pressedButton,
    ).forEach(addChips);
    addNotice();
    addHints(<(String, String)>[
      if (pinnedRun) ('Esc', 'Latest results'),
      if (logView == null && nodes.isNotEmpty) ('t', 'Log'),
      ('Ctrl+K', 'Commands'),
      ('?', 'Keys'),
      ('q', 'Back'),
    ]);
  }
  while (frame.length < height) {
    frame.add('');
  }
  return ProjectDashboardFrame(
    lines: frame
        .take(height)
        .map((String line) => theme.surface(_fit(line, width), theme.canvas))
        .toList(growable: false),
    targetRows: hitRows,
    selectAllRow: selectAllRow,
    logView: logView,
    checkboxes: checkboxes,
    disclosures: disclosures,
    buttons: buttons,
  );
}

/// [text] broken into lines of at most [width] columns at spaces.
List<String> _wrapWords(String text, int width) {
  List<String> lines = <String>[];
  String line = '';
  for (String word in text.split(' ')) {
    if (line.isEmpty) {
      line = word;
    } else if (Ansi.visibleLength('$line $word') <= width) {
      line = '$line $word';
    } else {
      lines.add(line);
      line = word;
    }
  }
  if (line.isNotEmpty) lines.add(line);
  return lines;
}

/// Plain [line] cut into rows of at most [width] terminal columns, at a
/// space in the second half of a row when there is one.
List<String> _wrapColumns(String line, int width) {
  if (width <= 0) return <String>[];
  if (line.isEmpty) return <String>[''];
  List<String> rows = <String>[];
  List<int> runes = line.runes.toList(growable: false);
  int start = 0;
  while (start < runes.length) {
    int columns = 0;
    int end = start;
    while (end < runes.length) {
      int next = runeColumns(runes[end]);
      if (columns + next > width && end > start) break;
      columns += next;
      end++;
    }
    if (end < runes.length) {
      for (int space = end; space > start + (end - start) ~/ 2; space--) {
        if (runes[space] == 0x20) {
          end = space;
          break;
        }
      }
    }
    rows.add(String.fromCharCodes(runes.sublist(start, end)));
    start = end;
    if (start < runes.length && runes[start] == 0x20) start++;
  }
  return rows;
}

/// Scroll by displayed rows, including wrapped compiler diagnostics. Only
/// wrap far enough back to fill this viewport and clamp at the oldest page.
({List<String> rows, int offset}) _projectOutputTail(
  List<String> logs,
  int width,
  int capacity,
  int offset,
) {
  if (capacity <= 0) return (rows: const [], offset: 0);
  final reversed = logs.reversed
      .expand((raw) => _wrapColumns(projectText(raw), width).reversed)
      .take(capacity + math.max(0, offset))
      .toList(growable: false);
  final start = math.max(0, reversed.length - capacity);
  return (rows: reversed.sublist(start).reversed.toList(), offset: start);
}

/// A target's output under its pinned [summary], [height] rows tall with the
/// section's own edges.
({List<String> lines, List<ButtonSpan> spans, int capacity, int offset})
_logSection({
  required List<String> logs,
  required ProjectOutputSummary? summary,
  required ProjectDashboardNode? node,
  required int width,
  required int height,
  required int offset,
  required MonitorTheme theme,
  required ButtonRowRender Function(int width) chips,
}) {
  final logCapacity = height - 2;
  final inner = width - 4;
  final logContent = <String>[];
  if (summary != null && (logCapacity > 1 || logs.isEmpty)) {
    // The reason stays pinned above the scrolling log tail.
    List<String> pinned = <String>[
      summary.title,
      for (String line in summary.lines)
        ..._wrapColumns(projectText(line), inner),
    ];
    final room = logs.isEmpty
        ? logCapacity
        : math.max(1, (logCapacity + 1) ~/ 2);
    if (room == 1 &&
        pinned.length > 1 &&
        summary.tone != ProjectSummaryTone.note) {
      pinned = [
        Ansi.ellipsize(
          '${pinned.first} ${pinned[1]}',
          inner,
          theme.glyphs.ellipsis,
        ),
      ];
    }
    if (pinned.length > room) {
      pinned = <String>[
        ...pinned.take(room - 1),
        Ansi.ellipsize(pinned[room - 1], inner, '...'),
      ];
    }
    logContent.addAll(<String>[
      theme.paint(
        pinned.first,
        '${theme.bold}${switch (summary.tone) {
          ProjectSummaryTone.failure => theme.danger,
          ProjectSummaryTone.warning => theme.warn,
          ProjectSummaryTone.note => theme.textStrong,
        }}',
      ),
      ...pinned.skip(1),
    ]);
    if (logCapacity - logContent.length >= 4) logContent.add('');
  }
  final capacity = logCapacity - logContent.length;
  final tail = _projectOutputTail(logs, inner, capacity, offset);
  for (final (index, line) in tail.rows.indexed) {
    logContent.add(
      theme.surface(
        _fit(line, inner),
        index.isOdd ? theme.listRowAlternate : theme.listRow,
      ),
    );
  }
  while (logContent.length < logCapacity) {
    logContent.add('');
  }
  final String lead = tail.offset == 0 ? '' : '${tail.offset} up  ';
  final section = _chipSection(
    title: <String>[
      'BUILD LOG',
      if (node != null) node.name,
      if (node != null && !node.isProject)
        node.target?.target ?? node.displayLabel,
    ].join(' / '),
    lead: lead,
    chips: chips(math.max(0, inner - lead.length - 13)),
    content: logContent,
    width: width,
    theme: theme,
  );
  return (
    lines: section.lines,
    spans: section.spans,
    capacity: capacity,
    offset: tail.offset,
  );
}
