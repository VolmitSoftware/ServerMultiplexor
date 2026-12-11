import 'dart:math' as math;

import '../../utils/charts/meter.dart';
import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/button.dart';
import '../../utils/terminal/char_width.dart';
import '../../utils/terminal/panel.dart';
import '../../utils/terminal/theme.dart';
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

class ProjectDashboardFrame {
  const ProjectDashboardFrame({
    required this.lines,
    required this.targetRows,
    required this.targetColumns,
    this.selectAllRow,
    this.checkboxes = const <int, ButtonSpan>{},
    this.disclosures = const <int, ButtonSpan>{},
    this.buttons = const <int, List<ButtonSpan>>{},
  });

  final List<String> lines;
  final Map<int, int> targetRows;
  final int targetColumns;
  final int? selectAllRow;
  final Map<int, ButtonSpan> checkboxes;
  final Map<int, ButtonSpan> disclosures;
  final Map<int, List<ButtonSpan>> buttons;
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
      'queued' || 'undelivered' => theme.warn,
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
      '${building.isEmpty ? '' : 'then '}'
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
    if (!const <String>{'preparing', 'running', 'delivering'}.contains(state)) {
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
      '${theme.paint(_fit(state, _stateWidth), theme.accent)}'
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
  bool reuse = false,
  String? pressedButton,
  bool showOutput = true,
  bool pinnedRun = false,
  ProjectOutputSummary? summary,
}) {
  int width = math.max(1, columns);
  int height = math.max(1, lines);
  List<String> frame = <String>[
    theme.paint('MULTIPLEXOR / PROJECTS', '${theme.bold}${theme.textStrong}'),
  ];
  Map<int, int> hitRows = <int, int>{};
  int targetColumns = 0;
  int? selectAllRow;
  Map<int, List<ButtonSpan>> buttons = <int, List<ButtonSpan>>{};
  Map<int, ButtonSpan> checkboxes = <int, ButtonSpan>{};
  Map<int, ButtonSpan> disclosures = <int, ButtonSpan>{};
  if (width < 40 || height < 12) {
    frame.addAll(
      _wrapWords(
        'Use a terminal at least 40 columns by 12 rows. Builds continue '
        'while this view is closed. q / Esc: detach',
        width,
      ),
    );
  } else {
    String runLabel = width >= 54
        ? 'No build runs. Press b to build or s to scan sources.'
        : 'No build runs. b build · s scan';
    if (run != null) {
      String timing = projectRunTiming(run, now);
      String built = projectRunSources(run);
      String identity =
          '${pinnedRun ? 'HISTORY ' : ''}'
          '${projectRunStatus(run).toUpperCase()}  '
          '${projectRunOutcome(run)} / ${projectRunProjects(run)}'
          '${built.isEmpty ? '' : ' / $built'}'
          '${run['changed'] == true ? ' / reuse on' : ''}';
      runLabel = '${_fit(identity, width - timing.length - 2)}  $timing';
    }
    frame.add(runLabel);
    // The tree keeps at least a dozen rows; a taller terminal spends up to
    // six more on what is building.
    frame.addAll(
      pinnedRun
          ? const <String>[]
          : _activity(
              runs,
              theme,
              now,
              width,
              ((height - 12) ~/ 3).clamp(0, 6),
            ),
    );
    frame.add(
      'p Limits: ${limits.jobs} jobs  ${limits.memoryMiB} MiB'
      '  ${limits.workers} workers   '
      '${reuse ? theme.paint('u Reuse: ON, unchanged targets skip Gradle', theme.warn) : 'u Reuse: off'}',
    );
    int bodyHeight = height - frame.length - 3;
    bool lateral = showOutput && width >= 120;
    int stackedTableHeight = math.min(
      math.max(4, nodes.length + 3),
      math.max(5, (bodyHeight * 0.65).floor()),
    );
    // A body too short for the table and at least one log line shows the
    // table alone; the log returns on a taller terminal.
    bool outputShown =
        showOutput && (lateral || bodyHeight - stackedTableHeight >= 3);
    int tableHeight = !outputShown || lateral ? bodyHeight : stackedTableHeight;
    int capacity = tableHeight - 3;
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
        8 + node.depth * 3 + Ansi.visibleLength(label),
      );
    }
    int fixedWidth = 4 + _stateWidth + _timeWidth + 2;
    // Beside the log the tree takes what its labels need, plus a detail
    // column when the log still keeps 60 columns.
    int lateralRoom = width - 61 - naturalIdentityWidth - fixedWidth;
    bool showDetail = lateral ? lateralRoom >= 18 : width >= 100;
    int tableWidth = !lateral
        ? width
        : showDetail
        ? naturalIdentityWidth + fixedWidth + math.min(44, lateralRoom)
        : (naturalIdentityWidth + fixedWidth).clamp(48, width - 49);
    targetColumns = tableWidth;
    bool showTime = lateral || tableWidth >= 68;
    int identityWidth = showDetail
        ? math.min(naturalIdentityWidth + 1, (tableWidth - 4) ~/ 2)
        : tableWidth - 4 - (_stateWidth + 1) - (showTime ? _timeWidth + 1 : 0);
    int detailWidth =
        tableWidth - 4 - identityWidth - _stateWidth - _timeWidth - 3;
    List<ProjectDashboardRow> targets = nodes
        .where((ProjectDashboardNode node) => node.depth == 0)
        .expand((ProjectDashboardNode node) => node.targets)
        .toList(growable: false);
    Set<String> buildableKeys = targets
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
    int headerRow = frame.length + 1;
    selectAllRow = buildable == 0 ? null : headerRow;
    if (buildable > 0) {
      checkboxes[headerRow] = const ButtonSpan(
        id: 'all',
        colStart: 6,
        colEnd: 9,
      );
    }
    List<String> table = <String>[
      '${_fit('    $allCheckbox ALL', identityWidth)} '
          '${_fit('STATE', _stateWidth)}'
          '${showTime ? ' ${_fit('TIME', _timeWidth)}' : ''}'
          '${showDetail ? ' DETAIL' : ''}',
    ];
    for (int index in visible) {
      ProjectDashboardNode node = nodes[index];
      ProjectDashboardRow? row = node.target;
      String branch = node.treePrefix(ascii: theme.glyphs.isAscii);
      String disclosure = !node.isBranch
          ? ' '
          : node.expanded
          ? theme.glyphs.isAscii
                ? 'v'
                : '▾'
          : theme.glyphs.isAscii
          ? '>'
          : '▸';
      String prefix = '${index == selected ? '>' : ' '} $branch';
      String label = nodeLabel(node);
      ProjectDashboardSource? source = sourceOf(node);
      if (source?.warning != null) {
        int cut = label.lastIndexOf(source!.tag);
        label =
            '${label.substring(0, cut)}${theme.paint(source.tag, theme.warn)}';
      }
      String identity = '$prefix$disclosure ${node.checkbox(checked)} $label';
      String state = node.status;
      String tone = _stateTone(theme, state, current: node.current);
      String rest =
          '${showTime ? ' ${_fit(row?.time(now) ?? '-', _timeWidth)}' : ''}'
          '${showDetail ? ' ${_fit(node.detail, detailWidth)}' : ''}';
      // A warning tone cut short by the column must not run on.
      String lead =
          '${_fit(identity, identityWidth)}'
          '${source?.warning == null ? '' : theme.reset}';
      String weight = index == selected
          ? '${theme.bold}${theme.textStrong}'
          : node.isBranch
          ? theme.bold
          : '';
      table.add(
        '${weight.isEmpty ? lead : theme.paint(lead, weight)} '
        '${theme.paint(_fit(state, _stateWidth), tone)}'
        '${rest.isEmpty ? '' : theme.paint(rest, theme.muted)}',
      );
      int screenRow = headerRow + table.length - 1;
      int disclosureColumn = 2 + Ansi.visibleLength(prefix);
      hitRows[screenRow] = index;
      if (node.buildKeys.isNotEmpty) {
        checkboxes[screenRow] = ButtonSpan(
          id: node.key,
          colStart: disclosureColumn + 2,
          colEnd: disclosureColumn + 5,
        );
      }
      if (node.isBranch) {
        disclosures[screenRow] = ButtonSpan(
          id: node.key,
          colStart: disclosureColumn,
          colEnd: disclosureColumn + 1,
        );
      }
    }
    if (nodes.isEmpty) {
      table.add('No projects. Press i to convert or s to scan.');
    }
    while (table.length < tableHeight - 2) {
      table.add('');
    }
    List<String> tablePanel = renderPanel(
      title:
          'PROJECTS / ${targets.length} '
          '${targets.length == 1 ? 'TARGET' : 'TARGETS'}',
      badge: '$checkedCount checked',
      content: table,
      width: tableWidth,
      theme: theme,
      emphasis: PanelEmphasis.active,
    );
    if (outputShown) {
      int logHeight = lateral ? bodyHeight : bodyHeight - tableHeight;
      int logWidth = lateral ? width - tableWidth - 1 : width;
      int logCapacity = math.max(0, logHeight - 2);
      List<String> logContent = <String>[];
      if (summary != null && logCapacity > 0) {
        // The reason stays pinned above the scrolling log tail.
        List<String> pinned = <String>[
          summary.title,
          for (String line in summary.lines)
            ..._wrapColumns(projectText(line), logWidth - 4),
        ];
        int room = math.max(1, logCapacity ~/ 2);
        if (pinned.length > room) {
          pinned = <String>[
            ...pinned.take(room - 1),
            Ansi.ellipsize(pinned[room - 1], logWidth - 4, '...'),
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
        if (logContent.length < logCapacity) logContent.add('');
      }
      List<String> logLines = logs.isEmpty
          ? <String>[
              if (summary == null)
                'Select a target to inspect its build output.',
            ]
          : logs;
      logContent.addAll(
        _projectOutputTail(
          logLines,
          logWidth - 4,
          logCapacity - logContent.length,
        ),
      );
      while (logContent.length < logCapacity) {
        logContent.add('');
      }
      ProjectDashboardNode? focused = nodes.isEmpty ? null : nodes[selected];
      List<String> logPanel = renderPanel(
        title: focused == null
            ? 'OUTPUT'
            : 'OUTPUT / ${focused.name}'
                  '${focused.isProject ? '' : ' / ${focused.target?.target ?? focused.displayLabel}'}',
        badge: 't hide',
        content: logContent,
        width: logWidth,
        theme: theme,
      );
      if (lateral) {
        for (int index = 0; index < bodyHeight; index++) {
          frame.add('${tablePanel[index]} ${logPanel[index]}');
        }
      } else {
        frame.addAll(tablePanel);
        frame.addAll(logPanel);
      }
    } else {
      frame.addAll(tablePanel);
    }
    frame.add(
      theme.paint(
        '${stale ? 'STALE: ' : ''}$notice',
        stale ? theme.warn : theme.muted,
      ),
    );
    List<ButtonSpec> actionButtons = <ButtonSpec>[
      const ButtonSpec(id: 'back', label: 'BACK', shortcut: 'q'),
      ButtonSpec(
        id: 'build',
        label: 'BUILD',
        shortcut: 'b',
        enabled: buildable > 0,
      ),
      // Shown only when they can act, so a fresh workspace keeps its
      // setup buttons in view.
      if (targets.any((ProjectDashboardRow row) => row.deliverable))
        const ButtonSpec(id: 'deploy', label: 'DELIVER', shortcut: 'd'),
      if (targets.any(
        (ProjectDashboardRow row) =>
            projectUnfinishedStates.contains(row.status),
      ))
        const ButtonSpec(id: 'retry', label: 'REBUILD FAILED', shortcut: 'r'),
      const ButtonSpec(id: 'limits', label: 'LIMITS', shortcut: 'p'),
      const ButtonSpec(id: 'locations', label: 'LOCATIONS', shortcut: 'o'),
      const ButtonSpec(id: 'setup', label: 'CONVERT', shortcut: 'i'),
      const ButtonSpec(id: 'actions', label: 'MORE'),
    ];
    // MORE reaches every action, so a narrow bar gives up the chips before
    // it rather than MORE itself.
    int barWidth() => actionButtons.fold(
      -1,
      (int total, ButtonSpec button) =>
          total +
          Ansi.visibleLength(button.labelFor(showShortcut: width >= 80)) +
          5,
    );
    while (actionButtons.length > 2 && barWidth() > width) {
      actionButtons.removeAt(actionButtons.length - 2);
    }
    ButtonRowRender actions = layoutButtonRow(
      buttons: actionButtons,
      width: width,
      theme: theme,
      showShortcuts: width >= 80,
      pressedId: pressedButton,
      indent: 0,
    );
    buttons[frame.length] = actions.spans;
    frame.add(actions.row);
    frame.add(
      _wholeHints(
        width < 80
            ? const <String>[
                'Space mark',
                'r rebuild failed',
                'd deliver',
                'i convert',
                'u reuse',
                'g source',
                'a/x all/none',
                'e/z tree',
                't output',
                'l full log',
              ]
            : const <String>[
                'Space check',
                'r rebuild failed',
                'd deliver',
                'u reuse',
                'g source',
                'l full log',
                'h history',
                'a all',
                'x clear',
                'e/z tree',
                't output',
                'Enter open',
                'm menu',
                's scan',
                'i convert',
              ],
        width,
      ),
    );
  }
  while (frame.length < height) {
    frame.add('');
  }
  return ProjectDashboardFrame(
    lines: frame
        .take(height)
        .map((String line) => _fit(line, width))
        .toList(growable: false),
    targetRows: hitRows,
    targetColumns: targetColumns,
    selectAllRow: selectAllRow,
    checkboxes: checkboxes,
    disclosures: disclosures,
    buttons: buttons,
  );
}

/// As many [hints] as fit [width], dropped whole from the end.
String _wholeHints(List<String> hints, int width) {
  List<String> shown = List<String>.of(hints);
  while (shown.length > 1 && Ansi.visibleLength(shown.join(' ')) > width) {
    shown.removeLast();
  }
  return shown.join(' ');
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

List<String> _projectOutputTail(List<String> logs, int width, int capacity) {
  List<String> result = <String>[];
  if (width <= 0 || capacity <= 0) return result;
  for (String raw in logs.reversed) {
    List<String> wrapped = _wrapColumns(projectText(raw), width);
    for (String row in wrapped.reversed) {
      result.add(row);
      if (result.length == capacity) return result.reversed.toList();
    }
  }
  return result.reversed.toList();
}
