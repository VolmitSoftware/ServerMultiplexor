part of 'project_dashboard.dart';

/// Keys and pointer: who gets an event, and what it means there.
extension _ProjectDashboardInput on ProjectDashboard {
  /// Scrolls or closes the full log. Its other keys wait until it closes.
  void _handleFullLog(TermEvent event) {
    final ProjectLogView? log = _frame?.logView;
    void scroll(int rows) =>
        _logOffset = math.max(0, (log?.offset ?? 0) + rows);
    final int page = math.max(1, (log?.capacity ?? 0) - 1);
    switch (event.kind) {
      case TermEventKind.arrowUp:
      case TermEventKind.wheelUp:
        scroll(1);
      case TermEventKind.arrowDown:
      case TermEventKind.wheelDown:
        scroll(-1);
      case TermEventKind.pageUp:
        scroll(page);
      case TermEventKind.pageDown:
        scroll(-page);
      case TermEventKind.home:
        // The view clamps the offset to the first line.
        _logOffset = 1 << 30;
      case TermEventKind.end:
        _logOffset = 0;
      case TermEventKind.escape:
        _showFullLog(false);
      case TermEventKind.char when event.char == 'q' || event.char == 'l':
        _showFullLog(false);
      default:
        break;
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

  String? _checkboxAt(TermEvent event) => _spanAt(event, _frame?.checkboxes);

  String? _spanAt(TermEvent event, Map<int, ButtonSpan>? spans) =>
      _hit(event, <ButtonSpan>[?spans?[event.row - 1]])?.id;

  ButtonSpan? _hit(TermEvent event, List<ButtonSpan> spans) => spans
      .where(
        (ButtonSpan span) =>
            event.col - 1 >= span.colStart && event.col - 1 < span.colEnd,
      )
      .firstOrNull;

  String? _buttonAt(TermEvent event) =>
      _hit(event, _frame?.buttons[event.row - 1] ?? const <ButtonSpan>[])?.id;

  ProjectDashboardNode? _rowAt(TermEvent event) {
    final int? row = _frame?.targetRows[event.row - 1];
    return row == null || row >= _nodes.length ? null : _nodes[row];
  }

  void _hover(TermEvent event) {
    final String? checkbox = _checkboxAt(event);
    final String? toggle = _spanAt(event, _frame?.disclosures);
    final ProjectDashboardNode? row = _rowAt(event);
    final String? over =
        _buttonAt(event) ??
        (checkbox == null ? null : projectCheckboxHover(checkbox)) ??
        (toggle == null ? null : projectToggleHover(toggle)) ??
        (row == null ? null : projectRowHover(row.key));
    if (over == _hovered) return;
    _hovered = over;
    _dirty = true;
  }

  /// The cells of button [id], or the top left corner while it is not shown.
  PopupAnchor _buttonAnchor(String id) {
    final List<(int, ButtonSpan)> cells = <(int, ButtonSpan)>[
      for (final MapEntry<int, List<ButtonSpan>> row
          in (_frame?.buttons ?? const <int, List<ButtonSpan>>{}).entries)
        for (final ButtonSpan span in row.value)
          if (span.id == id) (row.key, span),
    ];
    if (cells.isEmpty) return (top: 0, bottom: 1, start: 0, end: 1);
    return (
      top: cells.first.$1,
      bottom: cells.last.$1 + 1,
      start: cells.first.$2.colStart,
      end: cells.first.$2.colEnd,
    );
  }

  /// The label of the selected row, or More when no row is on screen.
  PopupAnchor _selectedAnchor() {
    final List<int> rows = <int>[
      for (final MapEntry<int, int> hit
          in (_frame?.targetRows ?? const <int, int>{}).entries)
        if (hit.value == _selected) hit.key,
    ];
    if (rows.isEmpty) return _buttonAnchor('m');
    final int start = rows
        .map((int row) => _frame!.checkboxes[row]?.colEnd ?? 2)
        .reduce(math.max);
    return (
      top: rows.first,
      bottom: rows.last + 1,
      start: start + 1,
      end: start + 2,
    );
  }

  void _openMenu(
    String title,
    List<PopupItem> items,
    PopupAnchor anchor, {
    String? selectedId,
  }) {
    _menuTarget = _selectedKey;
    _menu = PopupMenu(
      title: title,
      items: items,
      anchor: anchor,
      selectedId: selectedId,
    );
  }

  void _openActions(PopupAnchor anchor) {
    final ProjectDashboardSelection selection = _selection();
    final int checked = selection.checkedTargets.length;
    final ProjectDashboardNode? node = selection.node;
    final List<PopupItem> items = projectActionItems(selection);
    _openMenu(
      checked > 0
          ? '$checked checked'
          : node == null
          ? 'Projects'
          : node.depth == 0
          ? node.displayLabel
          : '${node.name} / ${node.target?.target ?? node.displayLabel}',
      items,
      anchor,
      selectedId: items.firstWhere((PopupItem item) => item.enabled).id,
    );
  }

  /// Runs button or menu row [id]: most stand for a key.
  Future<void> _activate(String id) async {
    if (pressSpaceMenu(_space, id)) return;
    if (AppTab.forHit(id) case final AppTab tab) {
      _goTo(tab);
      return;
    }
    if (id.startsWith(_rowPrefix)) {
      _reveal(id.substring(_rowPrefix.length));
      return;
    }
    switch (id) {
      case SpaceBackground.id:
        _openMenu('Space', spaceMenuItems(_space), _buttonAnchor(id));
      case projectViewButton:
        _openMenu('View', _viewItems(), _buttonAnchor(id), selectedId: 't');
      default:
        await _handleKey(switch (id) {
          'Esc' => const TermEvent(TermEventKind.escape),
          'Ctrl+K' => const TermEvent(TermEventKind.ctrlK),
          'PgUp' => const TermEvent(TermEventKind.pageUp),
          'PgDn' => const TermEvent(TermEventKind.pageDown),
          'Home' => const TermEvent(TermEventKind.home),
          'End' => const TermEvent(TermEventKind.end),
          _ => TermEvent(TermEventKind.char, char: id),
        });
    }
  }

  void _goTo(AppTab tab) {
    if (!tabs || tab == AppTab.projects) return;
    _next = tab;
    _active = false;
  }

  static const String _rowPrefix = 'row:';

  List<PopupItem> _viewItems() => projectViewItems(
    logShown: _frame?.logView != null,
    logged:
        _nodes.isNotEmpty &&
        (_nodes[_selected].target?.logPath.isNotEmpty ?? false),
    anyBranch: _knownBranches.isNotEmpty,
    anyTarget: _rows.any((ProjectDashboardRow row) => row.registered),
    anyChecked: _checked.isNotEmpty,
  );

  /// Selects row [key] and opens the branches it sits in.
  void _reveal(String key) {
    final ProjectDashboardNode? node = projectDashboardTree(
      _rows,
      const <String>{},
    ).where((ProjectDashboardNode node) => node.key == key).firstOrNull;
    if (node == null) return;
    _collapsed.removeAll(node.ancestors);
    _rebuildTree();
    _select(_nodes.indexWhere((ProjectDashboardNode node) => node.key == key));
  }

  static Iterable<PopupItem> _flat(List<PopupItem> items) => items.expand(
    (PopupItem item) =>
        item.children.isEmpty ? <PopupItem>[item] : _flat(item.children),
  );

  /// Every menu row that can run now, then every project and target.
  List<PaletteEntry> _searchable() {
    final Set<String> listed = <String>{};
    Iterable<PaletteEntry> found(
      List<PopupItem> items,
      String group, [
      String setting = '',
    ]) => _flat(items)
        .where(
          (PopupItem item) =>
              item.enabled && item.id != 'k' && listed.add(item.id),
        )
        .map(
          (PopupItem item) =>
              PaletteEntry(item.id, '$setting${item.label}', item.key, group),
        );
    return <PaletteEntry>[
      const PaletteEntry('m', 'Actions', 'm', 'Build'),
      if (_lastFailure != null)
        const PaletteEntry('f', 'Last error', 'f', 'Build'),
      ...found(projectActionItems(_selection()), 'Build'),
      ...found(_viewItems(), 'View'),
      if (NebulaLayer.supported(_theme))
        ...found(spaceMenuItems(_space), 'View', 'Space: '),
      const PaletteEntry('?', 'Shortcuts', '?', 'View'),
      if (tabs)
        for (final AppTab tab in AppTab.values)
          if (tab != AppTab.projects)
            PaletteEntry(tab.hitId, tab.label, tab.key, 'View'),
      for (final ProjectDashboardNode node in projectDashboardTree(
        _rows,
        const <String>{},
      ))
        PaletteEntry(
          '$_rowPrefix${node.key}',
          node.isProject
              ? node.name
              : '${node.name} / ${node.target?.target ?? node.displayLabel}',
          node.target?.status ?? '',
          'Go to',
        ),
    ];
  }

  List<PaletteEntry> _shortcuts() {
    final Set<String> listed = <String>{};
    Iterable<PaletteEntry> keys(List<PopupItem> items, String group) =>
        _flat(items)
            .where(
              (PopupItem item) => item.key.isNotEmpty && listed.add(item.key),
            )
            .map(
              (PopupItem item) => PaletteEntry(
                '',
                item.key == 'b' ? 'Build checked or selected' : item.label,
                item.key,
                group,
              ),
            );
    return <PaletteEntry>[
      const PaletteEntry('', 'Move selection', '↑ ↓', 'Move'),
      const PaletteEntry('', 'Expand or collapse', '← →', 'Move'),
      const PaletteEntry('', 'Check target', 'Space / v', 'Move'),
      const PaletteEntry('', 'Open selection', 'Enter', 'Move'),
      const PaletteEntry('', 'Scroll build log', 'PgUp PgDn', 'Move'),
      const PaletteEntry('', 'Find a command', 'Ctrl+K', 'Move'),
      if (tabs) const PaletteEntry('', 'Switch view', '1 2 Tab', 'Move'),
      const PaletteEntry('', 'Back', 'Esc / q', 'Move'),
      const PaletteEntry('', 'Actions', 'm', 'Build'),
      ...keys(projectActionItems(_selection()), 'Build'),
      ...keys(_viewItems(), 'View'),
      const PaletteEntry('', 'Redraw', 'R', 'View'),
    ];
  }

  Future<void> _handleEvent(TermEvent event) async {
    final CommandPalette? palette = _palette;
    if (palette != null) {
      final String? key = palette.handle(event);
      if (event.kind == TermEventKind.mouseMove) _dirty = true;
      if (!palette.closed) return;
      _palette = null;
      if (key == null || _selectionMoved(_paletteTarget)) return;
      await _activate(key);
      return;
    }
    final PopupMenu? menu = _menu;
    if (menu != null) {
      final String? before = menu.selectedId;
      final String? id = menu.handle(event);
      if (menu.selectedId != before) _dirty = true;
      if (!menu.closed) return;
      _menu = null;
      _hovered = null;
      if (id != null) {
        if (!_selectionMoved(_menuTarget)) await _activate(id);
        return;
      }
      if (event.kind != TermEventKind.mouseDown || event.button != 2) return;
    }
    switch (event.kind) {
      case TermEventKind.mouseMove:
        _hover(event);
      case TermEventKind.mouseDown:
        _press(event);
      case TermEventKind.mouseUp:
        await _release(event);
      case TermEventKind.wheelUp || TermEventKind.wheelDown:
        _wheel(event);
      default:
        _hovered = null;
        await _handleKey(event);
    }
  }

  bool _selectionMoved(String? target) {
    if (target == _selectedKey) return false;
    _notice = 'Selection changed · choose the command again';
    return true;
  }

  void _wheel(TermEvent event) {
    if (_fullLog) {
      _handleFullLog(event);
      return;
    }
    final ProjectLogView? log = _frame?.logView;
    final int delta = event.kind == TermEventKind.wheelUp ? -1 : 1;
    if (log != null &&
        event.row - 1 >= log.top &&
        event.row - 1 <= log.bottom) {
      _logOffset = math.max(0, log.offset - delta);
    } else {
      _select(_selected + delta);
    }
  }

  void _press(TermEvent event) {
    _pressedButton = null;
    _pressedCheckbox = null;
    _pressedDisclosure = null;
    final ProjectDashboardNode? row = _rowAt(event);
    if (event.button == 2 && row != null) {
      _select(_nodes.indexOf(row));
      _openActions((
        top: event.row - 1,
        bottom: event.row,
        start: event.col - 1,
        end: event.col,
      ));
    }
    if (event.button != 0) return;
    _pressedButton = _buttonAt(event);
    if (_pressedButton != null) return;
    _pressedCheckbox = _checkboxAt(event);
    _pressedDisclosure = _pressedCheckbox == null
        ? _spanAt(event, _frame?.disclosures)
        : null;
    if (row != null) _select(_nodes.indexOf(row));
  }

  Future<void> _release(TermEvent event) async {
    final String? button = _pressedButton;
    final String? checkbox = _pressedCheckbox;
    final String? disclosure = _pressedDisclosure;
    _pressedButton = null;
    _pressedCheckbox = null;
    _pressedDisclosure = null;
    if (event.button != 0) return;
    if (button != null && button == _buttonAt(event)) {
      button == 'm'
          ? _openActions(_buttonAnchor(button))
          : await _activate(button);
      return;
    }
    if (disclosure != null &&
        disclosure == _spanAt(event, _frame?.disclosures)) {
      // The tree can change between press and release.
      final int row = _nodes.indexWhere(
        (ProjectDashboardNode node) => node.key == disclosure,
      );
      if (row < 0) return;
      _select(row);
      _expand(!_nodes[_selected].expanded);
    }
    if (checkbox != null && checkbox == _checkboxAt(event)) {
      if (checkbox == 'all') {
        _selectAll(toggle: true);
        return;
      }
      final ProjectDashboardNode? node = _nodes
          .where((ProjectDashboardNode node) => node.key == checkbox)
          .firstOrNull;
      if (node != null) _toggleChecked(node);
    }
  }

  Future<void> _handleKey(TermEvent event) async {
    if (tabs) {
      final AppTab? tab = event.kind == TermEventKind.tab
          ? AppTab.projects.step(event.shift ? -1 : 1)
          : event.kind == TermEventKind.char
          ? AppTab.forKey(event.char)
          : null;
      if (tab != null) {
        _goTo(tab);
        return;
      }
    }
    if (event.kind == TermEventKind.char &&
        event.char == 'f' &&
        _lastFailure != null) {
      _palette = CommandPalette.text(
        title: 'Action failed',
        lines: [(text: _lastFailure!, failed: true)],
      );
      return;
    }
    if (_fullLog && event.kind != TermEventKind.ctrlC) {
      _handleFullLog(event);
      return;
    }
    if (event.kind == TermEventKind.ctrlK ||
        event.kind == TermEventKind.char && event.char == '?') {
      final help = event.kind != TermEventKind.ctrlK;
      _paletteTarget = _selectedKey;
      _palette = CommandPalette(
        help ? _shortcuts() : _searchable(),
        title: help ? 'Shortcuts' : 'Commands',
        reference: help,
      );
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
          _openActions(_selectedAnchor());
        }
      case TermEventKind.char:
        ProjectDashboardAction? action = switch (event.char) {
          'b' => ProjectDashboardAction.build,
          'B' => ProjectDashboardAction.buildMenu,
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
        if (event.char == 'm') _openActions(_selectedAnchor());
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
        if (event.char == 'u') _options.reuse = !_options.reuse;
        if (event.char == 'T') _options.skipTests = !_options.skipTests;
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
}
