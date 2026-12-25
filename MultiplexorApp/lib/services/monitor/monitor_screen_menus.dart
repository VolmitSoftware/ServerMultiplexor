part of 'monitor_screen.dart';

/// Dropdowns and context menus: what opens them, and what a row does.
extension _MonitorMenus on MonitorScreen {
  /// The header's dropdowns, which work as one menu bar.
  static const List<String> _bar = <String>[viewMenuHitId, workspaceMenuHitId];

  void _closeMenu() {
    _popup = null;
    _popupFrom = null;
    _popupTarget = null;
  }

  /// Opens [items] under the control [from], or at the pointer of [at].
  void _dropMenu(
    String title,
    List<PopupItem> Function() items, {
    String? from,
    TermEvent? at,
    String? target,
  }) {
    _clearPointer();
    _popupItems = items;
    _popupFrom = from;
    _popupTarget = target;
    _popup = PopupMenu(
      title: title,
      items: items(),
      anchor: at == null
          ? _anchorOf(from)
          : (top: at.row - 1, bottom: at.row, start: at.col - 1, end: at.col),
    );
  }

  PopupAnchor _anchorOf(String? id) {
    final List<MonitorHitbox> boxes = _controls
        .where((MonitorHitbox box) => box.id == id)
        .toList();
    if (boxes.isEmpty) {
      // Its control has no room on screen: hang from the end of the header.
      final int y = _stacked && _lastLines >= 30 ? 2 : 1;
      final int x = _lastColumns - 2;
      return (top: y, bottom: y, start: x, end: x);
    }
    return (
      top: boxes.first.row,
      bottom: boxes.last.row + 1,
      start: boxes.first.colStart,
      end: boxes.first.colEnd,
    );
  }

  /// Opens the menu [id] stands for. False for a control without one.
  bool _openMenu(String id) {
    switch (id) {
      case viewMenuHitId:
        _dropMenu('View', _viewItems, from: id);
      case workspaceMenuHitId:
        _dropMenu('Workspace', _workspaceItems, from: id);
      case rangeHitId:
        _dropMenu('Chart range', () => rangeMenuItems(_layout.range), from: id);
      case SpaceBackground.id:
        _dropMenu('Space', () => spaceMenuItems(_layout.space), from: id);
      case bulkMoreHitId:
        _openBulkMenu(from: id);
      case consoleMenuHitId:
        _openConsoleMenu(from: id);
      case serverMenuHitId:
        _openServerMenu(_actionTarget());
      default:
        return _openMachineMenu(id);
    }
    return true;
  }

  bool _openMachineMenu(String id, {TermEvent? at}) {
    if (!id.startsWith(machineHitPrefix) || machineAction == null) return false;
    MonitorMachine? machine() => _fleet.machines
        .where(
          (MonitorMachine item) =>
              item.id == id.substring(machineHitPrefix.length),
        )
        .firstOrNull;
    final MonitorMachine? opened = machine();
    if (opened == null || opened.id == localMachine) return false;
    _dropMenu(
      monitorPlainText(opened.name),
      () => switch (machine()) {
        null => const <PopupItem>[],
        final MonitorMachine current => machineMenuItems(current),
      },
      from: id,
      at: at,
    );
    return true;
  }

  List<PopupItem> _viewItems() => viewMenuItems(
    layout: _layout,
    list: _list,
    servers: _fleet.instances.isNotEmpty,
    zoomed: _zoomed,
    scenes: NebulaLayer.supported(theme),
  );

  List<PopupItem> _workspaceItems() {
    final bool remote = _tab == AppTab.remote;
    return workspaceMenuItems(
      remote: remote,
      networks: _groupedLocal || _snapshot.consumerName == 'plugin',
      software: !remote && newServerDialog != null,
      consoles: !remote && attachConsoles != null,
      update: update != null,
      machines: remote || machineAction == null
          ? null
          : _fleet.machines.skip(1).toList(),
    );
  }

  void _openSortMenu({TermEvent? at}) {
    if (_detailMode || _fleet.instances.isEmpty) return;
    final String current = '$sortHitPrefix${_list.sort.name}';
    _dropMenu(
      'Sort',
      () => sortMenuItems(_list),
      from: _controls.any((MonitorHitbox box) => box.id == current)
          ? current
          : '$sortHitPrefix${MonitorSort.name.name}',
      at: at,
    );
  }

  void _openConsoleMenu({String? from, TermEvent? at}) {
    if (_view == null) return;
    _dropMenu('Console', _consoleItems, from: from, at: at);
  }

  List<PopupItem> _consoleItems() => switch (_view) {
    null => const <PopupItem>[],
    final ConsoleView view => consoleMenuItems(
      view: view,
      wrap: _layout.wrap,
      zoomed: _zoomed,
      attach: _live(_consoleTarget ?? ''),
    ),
  };

  /// Everything that can be done to the checked servers at once.
  void _openBulkMenu({String? from, TermEvent? at}) {
    if (_selection.isEmpty) return;
    final int count = _targets.length;
    _dropMenu(
      count == 1 ? _snapshot.displayNameFor(_targets.single) : '$count servers',
      () => bulkMenuItems(
        remote: _tab == AppTab.remote,
        count: (InstanceBulkAction action) =>
            _targets.where((String id) => _refusal(action, id) == null).length,
        running: _targets.any(_live),
      ),
      from: from,
      at: at,
    );
  }

  /// The menu of [instance], or of every checked server when it is one of
  /// several. Only its own menu can stop a copy.
  void _openServerMenu(String? instance, {TermEvent? at}) {
    if (instance == null) return;
    final String from = _detailMode
        ? serverMenuHitId
        : '$serverHitPrefix$instance';
    if (!_detailMode &&
        _selection.checked.length > 1 &&
        _selection.checked.contains(instance) &&
        !operations.canStop(instance)) {
      return _openBulkMenu(from: from, at: at);
    }
    _dropMenu(
      _snapshot.displayNameFor(instance),
      () => _serverItems(instance),
      from: from,
      at: at,
      target: instance,
    );
  }

  List<PopupItem> _serverItems(String instance) {
    final InstanceFlags flags = _snapshot.flagsFor(instance);
    return serverMenuItems(
      latest: _latestFor(instance),
      remote: _tab == AppTab.remote,
      locked: flags.locked,
      isolated: flags.isolated,
      blocked: _snapshot.operationBlockReasonFor(instance) != null,
      busy: _pending(instance),
      elsewhere: _snapshot.addedMachineFor(instance) != null,
      machines: _snapshot.machines.isNotEmpty,
      stoppable: operations.canStop(instance),
      checked: _detailMode ? null : _selection.checked.contains(instance),
    );
  }

  /// The menu of whatever a right click landed on.
  void _openContext(TermEvent event) {
    final String? id = _hitAt(event);
    if (id == null) return;
    for (final String prefix in const <String>[
      serverHitPrefix,
      serverCheckHitPrefix,
      primaryHitPrefix,
    ]) {
      if (!id.startsWith(prefix)) continue;
      final String instance = id.substring(prefix.length);
      if (!_snapshot.instances.contains(instance)) return;
      if (_consoleFocused) _leaveConsole();
      _focusServer(instance);
      return _openServerMenu(instance, at: event);
    }
    if (id.startsWith(sortHitPrefix) ||
        id == selectAllHitId ||
        id == filterHitId && event.row < _lastLines) {
      _openSortMenu(at: event);
    } else if (id.startsWith('console:') || id == consoleMenuHitId) {
      _openConsoleMenu(at: event);
    } else if (!_openMachineMenu(id, at: event)) {
      _openMenu(id);
    }
  }

  Future<MonitorResult?> _handleMenu(PopupMenu popup, TermEvent event) async {
    final String? from = _popupFrom;
    final bool bar = _bar.contains(from) && popup.depth == 0;
    switch (event.kind) {
      case TermEventKind.ctrlK:
        _closeMenu();
        _openPalette();
        return null;
      case TermEventKind.arrowLeft when bar:
      case TermEventKind.arrowRight when bar && !popup.selectedOpens:
        _openMenu(_bar.firstWhere((String id) => id != from));
        return null;
      case TermEventKind.mouseMove when bar && !popup.covers(event):
        final String? id = _hitAt(event);
        if (id != from && _bar.contains(id)) _openMenu(id!);
        return null;
      case TermEventKind.mouseDown when !popup.covers(event):
        final String? id = _hitAt(event);
        _closeMenu();
        if (event.button == 2) {
          _openContext(event);
        } else if (id != null && id != from) {
          _openMenu(id);
        }
        return null;
      default:
        break;
    }
    final String? target = _popupTarget;
    final String? id = popup.handle(event);
    if (popup.closed) _closeMenu();
    if (id == null) return null;
    // The menu shows what could be done when it opened.
    if (_offered(_popupItems(), id)?.enabled != true) {
      _showNotice('No longer available');
      return null;
    }
    return _runCommand(id, target);
  }

  static PopupItem? _offered(List<PopupItem> items, String id) {
    for (final PopupItem item in items) {
      if (item.id == id && item.children.isEmpty) return item;
      final PopupItem? nested = _offered(item.children, id);
      if (nested != null) return nested;
    }
    return null;
  }

  /// Runs the row [id] of a menu or of the command search, on [target] when
  /// it is about one server.
  Future<MonitorResult?> _runCommand(String id, String? target) async {
    if (bulkActionForId(id) case final InstanceBulkAction action
        when id != bulkMoreHitId) {
      return _act(action, _targets);
    }
    if (instanceModalActionForId(id) case final InstanceModalAction action) {
      return _runInstanceAction(action, instance: target);
    }
    if (workspaceModalActionForId(id) case final WorkspaceModalAction action) {
      return _runWorkspaceAction(action);
    }
    if (machineActionForId(id) case (
      final MachineAction action,
      final String machine,
    )) {
      return _runMachineAction(action, machine);
    }
    switch (id) {
      case checkHitId when target != null:
        _selection.toggle(target, _snapshot);
        _checksChanged();
      case stopCopyHitId when target != null:
        operations.stop(target);
      case copyNamesHitId:
        _copy(<String>[
          for (final String id in target == null ? _targets : <String>[target])
            _snapshot.nameFor(id),
        ]);
      default:
        return _activateBase(id);
    }
    return null;
  }
}
