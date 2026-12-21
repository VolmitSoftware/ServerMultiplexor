import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import '../../utils/terminal/command_palette.dart';
import '../../utils/terminal/frame_patch.dart';
import '../../utils/terminal/nebula.dart';
import '../../utils/prompt/prompt_layer.dart';
import '../../utils/terminal/term_events.dart';
import '../../utils/terminal/term_io.dart';
import '../../utils/terminal/button.dart';
import '../../utils/terminal/theme.dart';
import '../../utils/user_prompt.dart' show PromptBackNavigation;
import '../monitor/log_tail.dart';
import 'project_build_service.dart';
import 'project_build_limits.dart';
import 'project_dashboard_model.dart';
import 'project_dashboard_prompts.dart';
import 'project_dashboard_sources.dart';
import 'project_dashboard_summary.dart';
import 'project_dashboard_tree.dart';
import 'project_dashboard_view.dart';
import 'project_remote.dart';
import 'project_source.dart';
import 'project_terminal.dart';

typedef ProjectDashboardPrompt =
    Future<List<String>?> Function(
      ProjectDashboardAction action,
      ProjectDashboardSelection selection,
    );

class ProjectDashboard {
  ProjectDashboard({
    required ProjectBuildService service,
    String? initialTarget,
    SpaceBackground? space,
  }) : this.withCallbacks(
         space: space,
         initialTarget: initialTarget,
         loadCatalog: service.catalog,
         loadStatus: service.status,
         loadLimits: service.limits,
         loadDestinations: service.destinations,
         loadRetained: service.store.retainedTargets,
         loadSources: service.store.sourceSelections,
         resolveSource: service.currentSource,
         loadState: service.store.dashboardState,
         saveState: service.store.saveDashboardState,
         command: service.command,
         remote: PterodactylProjectRemote(service.store.workspace),
       );

  ProjectDashboard.withCallbacks({
    this.initialTarget,
    SpaceBackground? space,
    required List<Map<String, Object?>> Function() loadCatalog,
    required Map<String, Object?> Function() loadStatus,
    required ProjectDashboardCommand command,
    ProjectBuildLimits Function()? loadLimits,
    List<Map<String, Object?>> Function()? loadDestinations,
    Set<String> Function()? loadRetained,
    Map<String, ProjectSource> Function()? loadSources,
    Future<ProjectSource> Function(String project)? resolveSource,
    Map<String, Object?> Function()? loadState,
    void Function(Map<String, Object?>)? saveState,
    ProjectDashboardPrompt? prompt,
    ProjectRemote? remote,
    ProjectTerminal? terminal,
    MonitorTheme? theme,
    Future<List<String>> Function(String, int)? logReader,
    Duration refreshInterval = const Duration(seconds: 1),
    Duration yieldInterval = const Duration(milliseconds: 10),
  }) : _space = space ?? SpaceBackground(),
       _loadCatalog = loadCatalog,
       _loadStatus = loadStatus,
       _loadLimits = loadLimits ?? ProjectBuildLimits.defaults,
       _loadDestinations = loadDestinations ?? (() => <Map<String, Object?>>[]),
       _loadRetained = loadRetained ?? (() => <String>{}),
       _sourceTracker = ProjectSourceTracker(
         loadSources ?? (() => const <String, ProjectSource>{}),
         resolveSource,
       ),
       _loadState = loadState ?? (() => <String, Object?>{}),
       _saveState = saveState ?? ((Map<String, Object?> state) {}),
       _command = command,
       _prompt =
           prompt ??
           ProjectDashboardPrompts(
             command,
             remote: remote,
             terminal: terminal,
           ).request,
       _terminal = terminal ?? const DartProjectTerminal(),
       _theme = theme ?? MonitorTheme.cached,
       _logReader = logReader ?? readLogTail,
       _refreshInterval = refreshInterval,
       _yieldInterval = yieldInterval;

  final String? initialTarget;
  final SpaceBackground _space;
  Map<String, Object?> _allocation = {};
  final List<Map<String, Object?>> Function() _loadCatalog;
  final Map<String, Object?> Function() _loadStatus;
  final ProjectBuildLimits Function() _loadLimits;
  final List<Map<String, Object?>> Function() _loadDestinations;
  final Set<String> Function() _loadRetained;
  final ProjectSourceTracker _sourceTracker;
  Map<String, ProjectDashboardSource> _sources =
      <String, ProjectDashboardSource>{};
  final Map<String, Object?> Function() _loadState;
  final void Function(Map<String, Object?>) _saveState;
  final ProjectDashboardCommand _command;
  final ProjectDashboardPrompt _prompt;
  final ProjectTerminal _terminal;
  final MonitorTheme _theme;
  final Future<List<String>> Function(String, int) _logReader;
  final Duration _refreshInterval;
  final Duration _yieldInterval;
  List<Map<String, Object?>> _catalog = <Map<String, Object?>>[];
  List<Map<String, Object?>> _runs = <Map<String, Object?>>[];
  List<ProjectDashboardRow> _rows = <ProjectDashboardRow>[];
  List<ProjectDashboardNode> _nodes = <ProjectDashboardNode>[];
  final Set<String> _checked = <String>{};
  final Set<String> _collapsed = <String>{};
  final Set<String> _knownBranches = <String>{};
  // Branches the saved state had open; consulted when branches first appear.
  Set<String> _savedExpanded = <String>{};
  ProjectBuildOptions _options = ProjectBuildOptions();
  String _savedState = '';
  DateTime? _lastSave;
  ProjectBuildLimits _limits = ProjectBuildLimits.defaults();
  List<Map<String, Object?>> _destinations = <Map<String, Object?>>[];
  // What the last refresh was built from, to skip rebuilding unchanged state.
  List<Map<String, Object?>>? _sourceCatalog;
  List<Map<String, Object?>>? _sourceRuns;
  String _sourceExtras = '';
  // Runs active at the last refresh, to report the ones that finish.
  Set<String> _activeRuns = <String>{};
  bool _firstRefresh = true;
  String? _pressedCheckbox;
  String? _pressedDisclosure;
  String? _pressedButton;
  List<String> _logLines = <String>[];
  ProjectOutputSummary? _summary;
  Map<String, Object?>? _run;
  ProjectDashboardFrame? _frame;
  String? _selectedKey;
  String? _runId;
  String? _previousFrame;
  NebulaLayer? _background;
  final _motion = Stopwatch();
  int _lastTick = -1;
  String _noticeText = '';
  DateTime? _noticeUntil;
  String? _lastFailure;
  bool _showIdleOutput = false;
  CommandPalette? _palette;
  String? _paletteTarget;
  bool _dirty = true;
  int _drawnSecond = -1;
  DateTime? _lastRefresh;
  DateTime? _lastFullFrame;
  DateTime? _lastLogRead;
  bool _stale = false;
  bool _active = false;
  bool _dispatching = false;
  String _dispatched = '';
  bool _readingLogs = false;
  // The row and state whose log is on screen; a finished row's log is not
  // read again until its state changes.
  String? _logsShown;
  bool _showOutput = true;
  int _selected = 0;
  int _logOffset = 0;
  int _patchCharacters = 0;
  int _lastColumns = 0;
  int _lastLines = 0;

  String get _notice => _noticeText;
  set _notice(String value) {
    if (value == _noticeText) return;
    _noticeUntil = DateTime.now().add(const Duration(seconds: 5));
    _noticeText = value;
    _dirty = true;
  }

  List<String> get _logs => _logLines;
  set _logs(List<String> value) {
    if (value.length == _logLines.length &&
        Iterable<int>.generate(
          value.length,
        ).every((int index) => value[index] == _logLines[index])) {
      return;
    }
    _logLines = value;
    _dirty = true;
  }

  Future<void> run() async {
    if (!_terminal.hasTerminal) {
      throw StateError(
        'Projects dashboard requires a terminal. Use projects list or projects status --json.',
      );
    }
    _active = true;
    _restoreState();
    try {
      _terminal.activate();
      _motion.start();
      while (_active) {
        _refresh();
        _readLogs();
        _render();
        TermEvent? event = _terminal.readEventTimeout(
          const Duration(milliseconds: 40),
        );
        if (event != null) {
          _dirty = true;
          await _handleEvent(event);
        }
        _persistState();
        await Future<void>.delayed(_yieldInterval);
      }
    } on TermInputUnavailable {
      _active = false;
    } finally {
      _active = false;
      _motion.stop();
      _persistState(force: true);
      _terminal.restore();
      // Builds run detached, but scans and deliveries run in this process,
      // so the shell prompt returns only once they end.
      if (_dispatching) {
        _terminal.write(
          'Finishing the $_dispatched; this exits when it is done.\r\n',
        );
      }
    }
  }

  void _restoreState() {
    Map<String, Object?> saved;
    try {
      saved = _loadState();
    } catch (_) {
      return;
    }
    List<String> strings(Object? value) => value is List<Object?>
        ? value.whereType<String>().toList(growable: false)
        : const <String>[];
    _checked.addAll(strings(saved['checked']));
    _savedExpanded = strings(saved['expanded']).toSet();
    if (saved['selected'] case String selected) _selectedKey = selected;
    _options = ProjectBuildOptions.fromJson(saved);
    _savedState = jsonEncode(_stateJson());
  }

  Map<String, Object?> _stateJson() => <String, Object?>{
    'checked': (_checked.toList()..sort()),
    'selected': _selectedKey,
    'expanded': (_knownBranches.difference(_collapsed).toList()..sort()),
    ..._options.toJson(),
  };

  /// Saves checks, cursor, open branches and build switches when they
  /// changed, at most once a second unless [force]d.
  void _persistState({bool force = false}) {
    DateTime now = DateTime.now();
    if (!force &&
        _lastSave != null &&
        now.difference(_lastSave!) < const Duration(seconds: 1)) {
      return;
    }
    // Before the first refresh the tree is unknown, so nothing changed yet.
    if (_firstRefresh) return;
    Map<String, Object?> state = _stateJson();
    String encoded = jsonEncode(state);
    if (encoded == _savedState) return;
    _lastSave = now;
    try {
      _saveState(state);
      _savedState = encoded;
    } catch (error) {
      _notice = 'Could not save dashboard state: ${projectText(error)}';
    }
  }

  void _refresh() {
    DateTime now = DateTime.now();
    if (_lastRefresh != null &&
        now.difference(_lastRefresh!) < _refreshInterval) {
      return;
    }
    _lastRefresh = now;
    try {
      List<Map<String, Object?>> catalog = _loadCatalog();
      final status = _loadStatus();
      Object? rawRuns = status['runs'];
      final allocation = status['allocation'];
      ProjectBuildLimits limits = _loadLimits();
      List<Map<String, Object?>> destinations = _loadDestinations();
      Set<String> retained = _loadRetained();
      Map<String, ProjectDashboardSource> sources = _sourceTracker.poll(now);
      String extras = jsonEncode(<Object?>[
        limits.toJson(),
        allocation,
        destinations,
        _runId,
        retained.toList()..sort(),
        sources.map(
          (String id, ProjectDashboardSource source) =>
              MapEntry<String, Object?>(id, source.toJson()),
        ),
      ]);
      List<Map<String, Object?>> runs = projectMaps(rawRuns);
      // Unchanged files come back as the same objects, so identical inputs
      // need no rebuild; active runs change constantly and always rebuild.
      if (!_stale &&
          identical(catalog, _sourceCatalog) &&
          _sameRuns(runs, _sourceRuns) &&
          extras == _sourceExtras &&
          !runs.any(
            (Map<String, Object?> run) => _activeRuns.contains(run['id']),
          )) {
        return;
      }
      _sourceCatalog = catalog;
      _sourceRuns = runs;
      _sourceExtras = extras;
      _dirty = true;
      _catalog = projectDashboardCatalog(catalog);
      _limits = limits;
      _allocation = allocation is Map<String, Object?> ? allocation : {};
      _sources = sources;
      _destinations = destinations;
      _runs = runs;
      _reportFinished(runs);
      Map<String, Object?>? pinned = _runId == null
          ? null
          : runs
                .where((Map<String, Object?> run) => run['id'] == _runId)
                .firstOrNull;
      if (_runId != null && pinned == null) {
        _runId = null;
        _notice = 'That run was pruned; showing the latest results.';
      }
      _run =
          pinned ??
          runs
              .where(
                (Map<String, Object?> run) =>
                    run['status'] == 'running' || run['status'] == 'preparing',
              )
              .firstOrNull ??
          runs.firstOrNull;
      _rows = pinned != null
          ? projectDashboardRows(catalog, pinned)
          : projectDashboardRows(
              catalog,
              runs.firstOrNull,
              earlier: runs.skip(1),
              retained: retained,
            );
      _checked.retainAll(
        _rows
            .where((ProjectDashboardRow row) => row.registered)
            .map((ProjectDashboardRow row) => row.key),
      );
      Set<String> branches = projectDashboardTree(_rows, <String>{})
          .where((ProjectDashboardNode node) => node.isBranch)
          .map((ProjectDashboardNode node) => node.key)
          .toSet();
      _collapsed.addAll(
        branches.difference(_knownBranches).difference(_savedExpanded),
      );
      _collapsed.retainAll(branches);
      _knownBranches
        ..clear()
        ..addAll(branches);
      if (_firstRefresh && initialTarget != null) {
        final target = projectDashboardTree(
          _rows,
          {},
        ).where((node) => node.key == initialTarget).firstOrNull;
        if (target != null) {
          _collapsed.removeAll(target.ancestors);
          _selectedKey = target.key;
        }
      }
      _savedExpanded = <String>{};
      _firstRefresh = false;
      _rebuildTree();
      _lastLogRead = null;
      if (_stale) _notice = 'Project state refreshed.';
      _stale = false;
    } catch (error) {
      _stale = true;
      _notice = 'Project state unavailable: ${projectText(error)}. Retrying.';
    }
  }

  static bool _sameRuns(
    List<Map<String, Object?>> runs,
    List<Map<String, Object?>>? previous,
  ) {
    if (previous == null || previous.length != runs.length) return false;
    for (int index = 0; index < runs.length; index++) {
      if (!identical(runs[index], previous[index])) return false;
    }
    return true;
  }

  /// Puts the outcome of a run that finished since the last refresh in the
  /// footer: what was built, delivered, or why not.
  void _reportFinished(List<Map<String, Object?>> runs) {
    Set<String> active = <String>{
      for (Map<String, Object?> run in runs)
        if (<String>{'queued', 'preparing', 'running'}.contains(run['status']))
          projectText(run['id']),
    };
    for (Map<String, Object?> run in runs) {
      String id = projectText(run['id']);
      if (!_activeRuns.contains(id) || active.contains(id)) continue;
      final result = _finishedText(run);
      if (const {'failed', 'interrupted'}.contains(run['status']) ||
          projectMaps(run['jobs']).any(
            (job) => const {
              'failed',
              'blocked',
              'interrupted',
            }.contains(job['status']),
          )) {
        _errorNotice(result);
      } else {
        _notice = result;
      }
    }
    _activeRuns = active;
  }

  String _finishedText(Map<String, Object?> run) {
    List<Map<String, Object?>> jobs = projectMaps(run['jobs']);
    ProjectRunTally tally = ProjectRunTally.of(jobs);
    String status = projectText(run['status']);
    if (status == 'cancelled') return 'Build cancelled.';
    if (status == 'interrupted') {
      return 'Build interrupted: ${projectText(run['error'])}';
    }
    if (tally.count('failed') > 0) {
      return '${tally.count('failed')} of ${jobs.length} targets failed '
          '(${tally.states}). Select a red row to see what went wrong, or '
          'press r to rebuild them.';
    }
    if (tally.count('built') + tally.count('reused') == 0) {
      return 'Build finished: ${projectText(run['error'] ?? status)}';
    }
    String warning =
        jobs
            .map((Map<String, Object?> job) => ProjectDelivery.of(job).failure)
            .where((String failure) => failure.isNotEmpty)
            .firstOrNull ??
        '';
    return 'Build finished: ${tally.states}'
        '${tally.deliveries.isEmpty ? '' : '; ${tally.deliveries}'}.'
        '${warning.isEmpty ? '' : ' $warning'}';
  }

  void _rebuildTree() {
    ProjectDashboardNode? previous = _nodes
        .where((ProjectDashboardNode node) => node.key == _selectedKey)
        .firstOrNull;
    _nodes = projectDashboardTree(_rows, _collapsed);
    int matched = _nodes.indexWhere(
      (ProjectDashboardNode node) => node.key == _selectedKey,
    );
    if (matched < 0 && _selectedKey != null) {
      ProjectDashboardNode? current = projectDashboardTree(_rows, <String>{})
          .where((ProjectDashboardNode node) => node.key == _selectedKey)
          .firstOrNull;
      for (String parent
          in (current?.ancestors ?? previous?.ancestors ?? <String>[])
              .reversed) {
        matched = _nodes.indexWhere(
          (ProjectDashboardNode node) => node.key == parent,
        );
        if (matched >= 0) break;
      }
      if (matched < 0) {
        matched = _nodes.indexWhere(
          (ProjectDashboardNode node) =>
              node.project == _selectedKey!.split(':').first,
        );
      }
    }
    _selected = matched >= 0
        ? matched
        : math.min(_selected, math.max(0, _nodes.length - 1));
    String? nextKey = _nodes.isEmpty ? null : _nodes[_selected].key;
    if (nextKey != _selectedKey) {
      _logs = <String>[];
      _summary = null;
      _logsShown = null;
      _lastLogRead = null;
      _logOffset = 0;
    }
    _selectedKey = nextKey;
  }

  void _readLogs() {
    if (!_showOutput || _readingLogs || _nodes.isEmpty) return;
    DateTime now = DateTime.now();
    if (_lastLogRead != null &&
        now.difference(_lastLogRead!) < _refreshInterval) {
      return;
    }
    _lastLogRead = now;
    ProjectDashboardNode node = _nodes[_selected];
    if (node.isBranch) {
      _summary = null;
      ProjectDashboardSource? source = node.isProject
          ? _sources[node.project]
          : null;
      if (!_showIdleOutput &&
          _runId == null &&
          source?.warning == null &&
          !node.targets.any(
            (row) =>
                row.active || row.error.isNotEmpty || row.warning.isNotEmpty,
          )) {
        _logs = [];
        return;
      }
      _logs = <String>[
        '${node.displayLabel}: ${node.buildKeys.where(_checked.contains).length}'
            ' / ${node.buildKeys.length} targets checked',
        if (source != null) 'source: ${source.label}',
        ?source?.warning,
        for (ProjectDashboardRow row in node.targets)
          '${row.target}: ${row.displayStatus}'
              '${row.detail.isEmpty ? '' : ' / ${row.detail}'}',
      ];
      return;
    }
    ProjectDashboardRow row = node.target!;
    _summary =
        projectUnfinishedStates.contains(row.status) && row.error.isNotEmpty
        ? (
            title: 'What went wrong:',
            lines: row.error.split('\n'),
            tone: ProjectSummaryTone.failure,
          )
        : row.warning.isNotEmpty
        ? (
            title: 'Delivery warning:',
            lines: <String>[row.warning],
            tone: ProjectSummaryTone.warning,
          )
        : row.displayStatus == 'reused'
        ? (
            title: 'Reused: sources unchanged, so Gradle did not run.',
            lines: <String>['The last jar was ${row.delivery.text}.'],
            tone: ProjectSummaryTone.note,
          )
        : row.detail.isNotEmpty
        ? (
            title: '${row.displayStatus}: ${row.detail}',
            lines: const <String>[],
            tone: ProjectSummaryTone.note,
          )
        : projectSourceSummary(node.depth == 0 ? _sources[node.project] : null);
    final details = row.allocationDetails;
    if (details.isNotEmpty) {
      final summary = _summary;
      _summary = (
        title: summary?.title ?? details.first,
        lines: [...?summary?.lines, ...details.skip(summary == null ? 1 : 0)],
        tone: summary?.tone ?? ProjectSummaryTone.note,
      );
    }
    if (row.logPath.isEmpty) {
      _logs = <String>[
        if (_summary == null && _showIdleOutput)
          'No output recorded for ${row.name} ${row.target}.',
      ];
      return;
    }
    if (_logsShown == _logIdentity(row) &&
        !<String>{
          'queued',
          'preparing',
          'running',
          'delivering',
        }.contains(row.status)) {
      return;
    }
    _readingLogs = true;
    unawaited(_loadLogs(row));
  }

  static String _logIdentity(ProjectDashboardRow row) =>
      '${row.key}|${row.runId}|${row.status}|${row.logPath}';

  Future<void> _loadLogs(ProjectDashboardRow row) async {
    try {
      List<String> logs = await _logReader(row.logPath, 500);
      if (_active &&
          row.key == _selectedKey &&
          _selected < _nodes.length &&
          _nodes[_selected].target?.logPath == row.logPath) {
        _logs = logs.map(projectText).toList(growable: false);
        _logsShown = _logIdentity(row);
      }
    } catch (error) {
      if (_active && row.key == _selectedKey) {
        _logs = <String>['Log unavailable: ${projectText(error)}'];
      }
    } finally {
      _readingLogs = false;
    }
  }

  void _select(int index) {
    if (_nodes.isEmpty) return;
    int selected = index.clamp(0, _nodes.length - 1);
    if (selected == _selected) return;
    _selected = selected;
    _selectedKey = _nodes[_selected].key;
    _logs = <String>[];
    _logsShown = null;
    _summary = null;
    _logOffset = 0;
    _lastLogRead = null;
  }

  void _toggleChecked(ProjectDashboardNode node) {
    List<String> keys = node.buildKeys;
    if (keys.isEmpty) {
      _notice =
          'This row is build history and is available for log inspection.';
      return;
    }
    if (keys.every(_checked.contains)) {
      _checked.removeAll(keys);
    } else {
      _checked.addAll(keys);
    }
    _lastLogRead = null;
  }

  void _selectAll({bool toggle = false}) {
    List<String> keys = _rows
        .where((ProjectDashboardRow row) => row.registered)
        .map((ProjectDashboardRow row) => row.key)
        .toList(growable: false);
    if (toggle && keys.every(_checked.contains)) {
      _checked.clear();
    } else {
      _checked.addAll(keys);
    }
    _lastLogRead = null;
  }

  void _expand(bool expanded) {
    if (_nodes.isEmpty) return;
    ProjectDashboardNode node = _nodes[_selected];
    if (!expanded && (!node.isBranch || !node.expanded)) {
      if (node.parentKey != null) {
        _select(
          _nodes.indexWhere(
            (ProjectDashboardNode item) => item.key == node.parentKey,
          ),
        );
      }
      return;
    }
    if (!node.isBranch) return;
    if (expanded && node.expanded) {
      if (node.targets.isNotEmpty) _select(_selected + 1);
      return;
    }
    expanded ? _collapsed.remove(node.key) : _collapsed.add(node.key);
    _rebuildTree();
  }

  String? _checkboxAt(TermEvent event) {
    return _spanAt(event, _frame?.checkboxes);
  }

  String? _spanAt(TermEvent event, Map<int, ButtonSpan>? spans) {
    ButtonSpan? span = spans?[event.row - 1];
    return span != null &&
            event.col - 1 >= span.colStart &&
            event.col - 1 < span.colEnd
        ? span.id
        : null;
  }

  String? _buttonAt(TermEvent event) {
    for (ButtonSpan button
        in _frame?.buttons[event.row - 1] ?? const <ButtonSpan>[]) {
      if (event.col - 1 >= button.colStart && event.col - 1 < button.colEnd) {
        return button.id;
      }
    }
    return null;
  }

  static const _commands = [
    PaletteEntry('b', 'Build projects', 'b'),
    PaletteEntry('d', 'Deliver artifacts', 'd'),
    PaletteEntry('l', 'Open full log', 'l'),
    PaletteEntry('t', 'Toggle build log', 't'),
    PaletteEntry('r', 'Rebuild failed targets', 'r'),
    PaletteEntry('s', 'Scan sources', 's'),
    PaletteEntry('g', 'Select source', 'g'),
    PaletteEntry('o', 'Destinations', 'o'),
    PaletteEntry('h', 'Build history', 'h'),
    PaletteEntry('i', 'Convert project', 'i'),
    PaletteEntry('p', 'Build limits', 'p'),
    PaletteEntry('u', 'Toggle reuse', 'u'),
    PaletteEntry('e', 'Expand all', 'e'),
    PaletteEntry('z', 'Collapse all', 'z'),
    PaletteEntry('a', 'Select all', 'a'),
    PaletteEntry('x', 'Clear checks', 'x'),
    PaletteEntry('c', 'Cancel build', 'c'),
    PaletteEntry('m', 'More actions', 'm'),
  ];

  Future<void> _handleEvent(TermEvent event) async {
    final palette = _palette;
    if (palette != null) {
      final key = palette.handle(event);
      if (!palette.closed) return;
      _palette = null;
      if (key == null) return;
      if (_paletteTarget != _selectedKey) {
        _notice = 'Selection changed · choose the command again';
        return;
      }
      if (key == SpaceBackground.id) {
        _space.toggle();
        return;
      }
      event = TermEvent(TermEventKind.char, char: key);
    }
    if (event.kind == TermEventKind.ctrlK ||
        event.kind == TermEventKind.char && event.char == '?') {
      final help = event.kind != TermEventKind.ctrlK;
      _pressedButton = null;
      _pressedCheckbox = null;
      _pressedDisclosure = null;
      _paletteTarget = _selectedKey;
      _palette = CommandPalette(
        [
          if (help) ...const [
            PaletteEntry('', 'Find a command', 'Ctrl+K'),
            PaletteEntry('', 'Move selection', '↑ ↓'),
            PaletteEntry('', 'Expand or collapse', '← →'),
            PaletteEntry('', 'Check target', 'Space / v'),
            PaletteEntry('', 'Open selection', 'Enter'),
            PaletteEntry('', 'Scroll build log', 'PgUp PgDn'),
            PaletteEntry('', 'Back', 'Esc / q'),
            PaletteEntry('', 'Force stop build', 'k'),
            PaletteEntry('', 'Redraw', 'R'),
          ],
          if (_lastFailure != null) const PaletteEntry('f', 'Last error', 'f'),
          ..._commands,
          if (!help && NebulaLayer.supported(_theme))
            PaletteEntry(SpaceBackground.id, _space.commandLabel),
          if (!help) const PaletteEntry('?', 'Keyboard shortcuts', '?'),
        ],
        title: help ? 'Project shortcuts' : 'Project commands',
        reference: help,
      );
      return;
    }
    if (event.kind == TermEventKind.char &&
        event.char == 'f' &&
        _lastFailure != null) {
      _palette = CommandPalette.message(_lastFailure!);
      return;
    }
    switch (event.kind) {
      case TermEventKind.escape:
        if (_runId != null) {
          _runId = null;
          _lastRefresh = null;
          _sourceCatalog = null;
          _lastLogRead = null;
          _logs = [];
        } else {
          _active = false;
        }
      case TermEventKind.ctrlC:
        _active = false;
      case TermEventKind.wheelUp:
      case TermEventKind.wheelDown:
        final log = _frame?.logView;
        final delta = event.kind == TermEventKind.wheelUp ? -1 : 1;
        if (log != null &&
            event.row - 1 >= log.top &&
            event.row - 1 <= log.bottom) {
          _logOffset = math.max(0, log.offset - delta);
        } else {
          _select(_selected + delta);
        }
      case TermEventKind.arrowUp:
        _select(_selected - 1);
      case TermEventKind.arrowDown:
        _select(_selected + 1);
      case TermEventKind.home:
        _select(0);
      case TermEventKind.end:
        _select(_nodes.length - 1);
      case TermEventKind.arrowLeft:
        _expand(false);
      case TermEventKind.arrowRight:
        _expand(true);
      case TermEventKind.pageUp:
      case TermEventKind.pageDown:
        final log = _frame?.logView;
        if (log != null) {
          final page = math.max(1, log.capacity - 1);
          final delta = event.kind == TermEventKind.pageUp ? page : -page;
          _logOffset = math.max(0, log.offset + delta);
        }
      case TermEventKind.enter:
        if (_nodes.isNotEmpty && _nodes[_selected].isBranch) {
          _expand(!_nodes[_selected].expanded);
        } else {
          await _action(ProjectDashboardAction.actions);
        }
      case TermEventKind.mouseDown:
        _pressedCheckbox = null;
        _pressedDisclosure = null;
        _pressedButton = event.button == 0 ? _buttonAt(event) : null;
        if (_pressedButton != null) break;
        _pressedCheckbox = event.button == 0 ? _checkboxAt(event) : null;
        if (_pressedCheckbox != null) {
          int? row = _frame?.targetRows[event.row - 1];
          if (row != null) _select(row);
          break;
        }
        _pressedDisclosure = event.button == 0
            ? _spanAt(event, _frame?.disclosures)
            : null;
        if (_pressedDisclosure != null) {
          _select(_frame!.targetRows[event.row - 1]!);
          break;
        }
        if (event.button == 0 &&
            event.col > 0 &&
            event.col <= (_frame?.targetColumns ?? 0)) {
          int? row = _frame?.targetRows[event.row - 1];
          if (row != null) {
            _select(row);
          }
        }
      case TermEventKind.mouseUp:
        String? disclosure = _pressedDisclosure;
        _pressedDisclosure = null;
        int disclosed = _nodes.indexWhere(
          (ProjectDashboardNode node) => node.key == disclosure,
        );
        // The tree can change between press and release; a vanished branch
        // is ignored.
        if (event.button == 0 &&
            disclosure != null &&
            disclosed >= 0 &&
            disclosure == _spanAt(event, _frame?.disclosures)) {
          _select(disclosed);
          _expand(!_nodes[_selected].expanded);
        }
        String? button = _pressedButton;
        _pressedButton = null;
        if (event.button == 0 && button != null && button == _buttonAt(event)) {
          if (button == 'back') {
            _active = false;
          } else if (button == SpaceBackground.id) {
            _space.toggle();
          } else {
            await _action(ProjectDashboardAction.values.byName(button));
          }
        }
        String? pressed = _pressedCheckbox;
        _pressedCheckbox = null;
        if (event.button == 0 &&
            pressed != null &&
            pressed == _checkboxAt(event)) {
          ProjectDashboardNode? node = _nodes
              .where((ProjectDashboardNode node) => node.key == pressed)
              .firstOrNull;
          if (pressed == 'all') {
            _selectAll(toggle: true);
          } else if (node != null) {
            _toggleChecked(node);
          }
        }
      case TermEventKind.char:
        ProjectDashboardAction? action = switch (event.char) {
          'm' => ProjectDashboardAction.actions,
          'b' => ProjectDashboardAction.build,
          's' => ProjectDashboardAction.scan,
          'i' => ProjectDashboardAction.setup,
          'h' => ProjectDashboardAction.history,
          'r' => ProjectDashboardAction.retry,
          'c' => ProjectDashboardAction.cancel,
          'k' => ProjectDashboardAction.kill,
          'd' => ProjectDashboardAction.deploy,
          'l' => ProjectDashboardAction.logs,
          'p' => ProjectDashboardAction.limits,
          'o' => ProjectDashboardAction.locations,
          'g' => ProjectDashboardAction.source,
          _ => null,
        };
        if (event.char == 'q') _active = false;
        if ((event.char == ' ' || event.char == 'v') && _nodes.isNotEmpty) {
          _toggleChecked(_nodes[_selected]);
        }
        if (event.char == 'a') _selectAll();
        if (event.char == 'e' || event.char == 'z') {
          _collapsed.clear();
          if (event.char == 'z') _collapsed.addAll(_knownBranches);
          _rebuildTree();
        }
        if (event.char == 't') {
          _showOutput = !_showOutput || _frame?.logView == null;
          _showIdleOutput = _showOutput;
          _lastLogRead = null;
        }
        if (event.char == 'u') {
          _options.reuse = !_options.reuse;
          _notice = _options.reuse
              ? 'Reuse on: a target with unchanged sources skips Gradle and '
                    'delivers its last jar.'
              : 'Reuse off: Gradle runs for every target you build.';
        }
        if (event.char == 'x') {
          _checked.clear();
          _lastLogRead = null;
        }
        if (event.char == 'R') {
          _lastRefresh = null;
          _sourceCatalog = null;
          _previousFrame = null;
        }
        if (action != null) await _action(action);
      default:
        break;
    }
  }

  Future<void> _action(ProjectDashboardAction action) async {
    if (_dispatching) {
      _notice =
          'A command is being submitted. Navigation and log inspection remain available.';
      return;
    }
    List<String>? command;
    _motion.stop();
    _terminal.restore();
    try {
      command = await PromptLayer.over(
        _frame?.lines ?? const [],
        () => _prompt(
          action,
          ProjectDashboardSelection(
            spaceEnabled: _space.enabled,
            row: _nodes.isEmpty ? null : _nodes[_selected].target,
            node: _nodes.isEmpty ? null : _nodes[_selected],
            rows: _rows,
            checkedTargets: List<String>.unmodifiable(
              _rows
                  .where(
                    (ProjectDashboardRow row) => _checked.contains(row.key),
                  )
                  .map((ProjectDashboardRow row) => row.key),
            ),
            limits: _limits,
            destinations: _destinations,
            run: _run,
            runs: _runs,
            pinned: _runId != null,
            catalog: _catalog,
            options: _options,
          ),
        ),
      );
    } on PromptBackNavigation {
      return;
    } catch (error) {
      _errorNotice('Action failed: ${projectText(error)}');
      return;
    } finally {
      _terminal.activate();
      _motion.start();
      _previousFrame = null;
    }
    if (command == null || command.isEmpty) return;
    if (command.first == 'notice') {
      _notice = command[1];
      return;
    }
    if (command.first == 'view') {
      _runId = command[1].isEmpty ? null : command[1];
      _sourceCatalog = null;
      _lastRefresh = null;
      _lastLogRead = null;
      _logs = <String>[];
      return;
    }
    _dispatching = true;
    _dispatched = command.first;
    _notice = 'Submitting ${command.first}...';
    unawaited(_execute(command));
  }

  Future<void> _execute(List<String> arguments) async {
    List<String> output = <String>[];
    List<String> errors = <String>[];
    int retried = arguments.first == 'retry'
        ? projectMaps(
                _runs
                    .where(
                      (Map<String, Object?> run) => run['id'] == arguments[1],
                    )
                    .firstOrNull?['jobs'],
              )
              .where(
                (Map<String, Object?> job) =>
                    projectUnfinishedStates.contains(job['status']),
              )
              .length
        : 0;
    try {
      int code = await _command(
        arguments,
        output: (String line) {
          output.add(line);
          // Progress lines show while the command runs; its JSON result is
          // summarised once it ends.
          if (!line.trimLeft().startsWith('{')) _notice = projectText(line);
        },
        error: (String line) {
          errors.add(line);
          _notice = projectText(line);
        },
      );
      final result = projectCommandSummary(
        arguments,
        code: code,
        output: output,
        errors: errors,
        catalog: _catalog,
        retried: retried,
      );
      if (code != 0) {
        _errorNotice([result, ...errors.map(projectText)].join(' · '));
      } else {
        _notice = result;
      }
      if (code == 0 && <String>{'build', 'retry'}.contains(arguments.first)) {
        _runId = null;
      }
    } catch (error) {
      _errorNotice('${arguments.first} failed: ${projectText(error)}');
    } finally {
      _dispatching = false;
      _lastRefresh = null;
      _lastLogRead = null;
    }
  }

  void _errorNotice(String message) {
    _lastFailure = projectText(message);
    _notice = 'f details · $_lastFailure';
    _noticeUntil = DateTime.now().add(const Duration(seconds: 12));
  }

  void _render() {
    DateTime now = DateTime.now();
    if (!_dispatching &&
        !_stale &&
        _noticeUntil != null &&
        now.isAfter(_noticeUntil!)) {
      _notice = '';
      _noticeUntil = null;
    }
    int second = now.millisecondsSinceEpoch ~/ 1000;
    // A resize during a write belongs to the next frame. Remember only
    // the geometry the current layout actually used.
    final columns = _terminal.columns, lines = _terminal.lines;
    final resized = _lastColumns != columns || _lastLines != lines;
    final tick =
        _motion.elapsedMilliseconds ~/ NebulaLayer.interval.inMilliseconds;
    // Reuse the project layout and log on animation-only ticks.
    if (!_dirty &&
        !resized &&
        (_activeRuns.isEmpty || second == _drawnSecond)) {
      if (_palette == null && _background != null && tick != _lastTick) {
        _paint(now, tick);
      }
      return;
    }
    _dirty = false;
    _drawnSecond = second;
    if (resized) _previousFrame = null;
    _lastColumns = columns;
    _lastLines = lines;
    _frame = renderProjectDashboard(
      space: _space,
      columns: columns,
      lines: lines,
      nodes: _nodes,
      checked: _checked,
      limits: _limits,
      selected: _selected,
      run: _run,
      runs: _runs,
      allocation: _allocation,
      sources: _sources,
      reuse: _options.reuse,
      logs: _logs,
      logOffset: _logOffset,
      notice: _notice,
      stale: _stale,
      theme: _theme,
      now: now,
      pressedButton: _pressedButton,
      pressedDisclosure: _pressedDisclosure,
      showOutput: _showOutput,
      pinnedRun: _runId != null,
      summary: _showOutput ? _summary : null,
    );
    _logOffset = _frame!.logView?.offset ?? _logOffset;
    _background = _space.active(_theme)
        ? NebulaLayer(_frame!.lines, columns, _theme)
        : null;
    _paint(now, tick);
  }

  void _paint(DateTime now, int tick) {
    _lastTick = tick;
    final base = _background?.rowsAt(tick) ?? _frame!.lines;
    final next =
        (_palette?.render(base, _lastColumns, _lastLines, _theme) ?? base).join(
          '\n',
        );
    String patch = renderTerminalPatch(previous: _previousFrame, next: next);
    bool full =
        _previousFrame == null ||
        terminalFullFrameCheckpointDue(
          charactersSinceFullFrame: _patchCharacters,
          nextPatchCharacters: patch.length,
          elapsedSinceFullFrame: _lastFullFrame == null
              ? Duration.zero
              : now.difference(_lastFullFrame!),
        );
    if (full) {
      patch = renderTerminalPatch(previous: null, next: next);
      _patchCharacters = 0;
      _lastFullFrame = now;
    } else {
      _patchCharacters += patch.length;
    }
    _terminal.write(synchronizeTerminalPatch(patch.replaceAll('\n', '\r\n')));
    _previousFrame = next;
  }
}
