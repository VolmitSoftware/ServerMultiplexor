part of 'monitor_screen.dart';

/// What the dashboard does once a key, a click or a command has been
/// understood.
extension _MonitorActions on MonitorScreen {
  /// The server a per-server action applies to: the detailed one, or the
  /// focused row.
  String? _actionTarget() {
    if (_detailMode) {
      return _detailInstance.isEmpty ? null : _detailInstance;
    }
    return _selectedInstance;
  }

  /// The servers a power key applies to: the checked ones, else the focused.
  List<String> get _targets => _detailMode || _selection.isEmpty
      ? <String>[?_actionTarget()]
      : _selection.targets(_snapshot);

  // --- focus -----------------------------------------------------------------

  void _focusRow(int index) {
    final int count = _snapshot.instances.length;
    // Clamped, not wrapped: a wheel roll past the last server should stop
    // there rather than jump to the top of the list.
    if (count > 0) _selectedIndex = index.clamp(0, count - 1);
  }

  void _moveSelection(int delta) {
    if (!_detailMode) return _focusRow(_selectedIndex + delta);
    final int index = _snapshot.instances.indexOf(_detailInstance);
    if (index < 0) return;
    _focusRow(index + delta);
    _detailInstance = _selectedInstance ?? _detailInstance;
  }

  void _focusServer(String instance) {
    final int index = _snapshot.instances.indexOf(instance);
    if (index < 0) return;
    _selectedIndex = index;
    if (_detailMode) _detailInstance = instance;
  }

  /// Moves the focus and checks both rows it touched.
  void _extendSelection(int delta) {
    final String? from = _selectedInstance;
    if (_detailMode || from == null) return;
    _moveSelection(delta);
    _selection.set(<String>[from, _selectedInstance!], checked: true);
  }

  void _checksChanged() => _relist();

  void _enterDetail() {
    final String? instance = _selectedInstance;
    if (_detailMode || instance == null) return;
    _detailMode = true;
    _detailInstance = instance;
  }

  // --- keys ------------------------------------------------------------------

  Future<MonitorResult?> _handleAction(MonitorAction action) async {
    switch (action) {
      case MonitorAction.up:
        _moveSelection(-1);
      case MonitorAction.down:
        _moveSelection(1);
      case MonitorAction.extendUp:
        _extendSelection(-1);
        _checksChanged();
      case MonitorAction.extendDown:
        _extendSelection(1);
        _checksChanged();
      case MonitorAction.first:
        _focusRow(0);
      case MonitorAction.last:
        _focusRow(_snapshot.instances.length - 1);
      case MonitorAction.pageUp:
        _view?.page(1);
      case MonitorAction.pageDown:
        _view?.page(-1);
      case MonitorAction.focusConsole:
        _focusConsole();
      case MonitorAction.zoom:
        if (_selectedInstance != null) _toggleZoom();
      case MonitorAction.find:
        if (_selectedInstance != null) {
          _focusConsole();
          _openFind();
        }
      case MonitorAction.slash:
        _prompt.open(PromptMode.slash, text: '/');
      case MonitorAction.filter:
        _openFilter();
      case MonitorAction.sort:
        _openSortMenu();
      case MonitorAction.open:
        if (_groupedLocal && !_detailMode && _fleet.instances.isEmpty) {
          return _runWorkspaceAction(WorkspaceModalAction.newInstance);
        }
        _openInstanceModal(_actionTarget());
      case MonitorAction.detail:
        _enterDetail();
      case MonitorAction.toggleSelection:
      case MonitorAction.checkNext:
        final String? focused = _selectedInstance;
        if (_detailMode || focused == null) return null;
        _selection.toggle(focused, _snapshot);
        if (action == MonitorAction.checkNext) _moveSelection(1);
        _checksChanged();
      case MonitorAction.selectAll:
        if (!_detailMode) _selection.toggleAll(_snapshot);
        _checksChanged();
      case MonitorAction.invertSelection:
        if (!_detailMode) _selection.invert(_snapshot);
        _checksChanged();
      case MonitorAction.clearSelection:
        if (!_detailMode) _selection.clear();
        _checksChanged();
      case MonitorAction.setPrimary:
        return _detailMode
            ? null
            : _runInstanceAction(InstanceModalAction.makeActive);
      case MonitorAction.start:
        return _act(InstanceBulkAction.start, _targets);
      case MonitorAction.stop:
        return _act(InstanceBulkAction.stop, _targets);
      case MonitorAction.restart:
        // On its own, a stopped server is one that should be running.
        final List<String> targets = _targets;
        return _act(
          targets.length == 1 && !_live(targets.single)
              ? InstanceBulkAction.start
              : InstanceBulkAction.restart,
          targets,
        );
      case MonitorAction.kill:
        return _act(InstanceBulkAction.forceStop, _targets);
      case MonitorAction.delete:
        return _act(InstanceBulkAction.delete, _targets);
      case MonitorAction.attach:
        return _runInstanceAction(InstanceModalAction.console);
      case MonitorAction.consolesGrid:
        return _openConsoles();
      case MonitorAction.newInstance:
        return _runWorkspaceAction(WorkspaceModalAction.newInstance);
      case MonitorAction.projects:
        return _runWorkspaceAction(WorkspaceModalAction.projects);
      case MonitorAction.attention:
        if (!_groupedLocal) return null;
        return _runWorkspaceAction(WorkspaceModalAction.attention);
      case MonitorAction.resumeBuilds:
        await _resumeBuilds();
      case MonitorAction.bulkMenu:
        if (!_detailMode && !_selection.isEmpty) {
          _openMenu(bulkMoreHitId);
        } else if (_tab == AppTab.remote) {
          _openServerMenu(_actionTarget());
        } else {
          return _runWorkspaceAction(WorkspaceModalAction.buildTuning);
        }
      case MonitorAction.menu:
        _openServerMenu(_actionTarget());
      case MonitorAction.workspaceCard:
        if (!_detailMode) _openMenu(workspaceMenuHitId);
      case MonitorAction.versions:
        _openVersions();
      case MonitorAction.toggleList:
        _toggleList();
      case MonitorAction.update:
        return _detailMode ? null : _updateAction();
      case MonitorAction.commands:
        _openPalette();
      case MonitorAction.shortcuts:
        _openPalette(help: true);
      case MonitorAction.activity:
        _openActivity();
      case MonitorAction.localTab:
        return _switchTo(AppTab.local);
      case MonitorAction.remoteTab:
        return _switchTo(AppTab.remote);
      case MonitorAction.nextTab:
        return _switchTo(_tab.step(1));
      case MonitorAction.previousTab:
        return _switchTo(_tab.step(-1));
      case MonitorAction.switchConsumer:
        return _groupedLocal ? null : const MonitorSwitchConsumer();
      case MonitorAction.cycleRange:
        _layout.range = nextRange(_layout.range);
      case MonitorAction.back:
        _back();
      case MonitorAction.quit:
        return const MonitorQuit();
      case MonitorAction.repaint:
      case MonitorAction.none:
        return null;
    }
    return null;
  }

  Future<MonitorResult?> _switchTo(AppTab tab) async => tab == AppTab.projects
      ? _runWorkspaceAction(WorkspaceModalAction.projects)
      : tab == _tab
      ? null
      : const MonitorSwitchView();

  void _toggleList() {
    if (_detailMode || !_stacked || _fleet.instances.isEmpty) return;
    _layout.toggleList();
    _clearPointer();
  }

  void _toggleWrap() {
    _layout.wrap = !_layout.wrap;
    _showNotice(_layout.wrap ? 'Long lines wrap' : 'Long lines are cut');
  }

  /// Escape leaves one thing at a time: the detail view, the checks, the
  /// filter, the hidden list. It never quits: one press too many would cost
  /// the session.
  void _back() {
    if (_detailMode) {
      _detailMode = false;
      _detailInstance = '';
    } else if (!_selection.isEmpty) {
      _selection.clear();
      _checksChanged();
    } else if (_list.filter.trim().isNotEmpty) {
      _setFilter('');
    } else if (_layout.listHidden) {
      _layout.toggleList();
    } else {
      _showNotice('Press q to quit');
    }
  }

  /// Sorts by [sort], or by the next column when it is null.
  void _sortBy(MonitorSort? sort) {
    final MonitorListView list = _list;
    if (sort == null) {
      list
        ..sort = MonitorSort
            .values[(list.sort.index + 1) % MonitorSort.values.length]
        ..reversed = false;
      _showNotice('Sorted by ${list.sort.label}');
    } else {
      list.sortBy(sort);
    }
    _relist();
  }

  // --- clicks ----------------------------------------------------------------

  /// Runs whatever the region [id] on the dashboard names. Every id comes
  /// from `monitor_hitbox.dart`, the same constants the builders draw their
  /// chips from, so this switch and the bars cannot drift apart.
  Future<MonitorResult?> _activateBase(String id) async {
    String? after(String prefix) =>
        id.startsWith(prefix) ? id.substring(prefix.length) : null;
    if (after(primaryHitPrefix) case final String instance) {
      return _groupedLocal && _snapshot.instances.contains(instance)
          ? _runInstanceAction(
              InstanceModalAction.makeActive,
              instance: instance,
            )
          : null;
    }
    if (after(serverCheckHitPrefix) case final String instance) {
      _selection.toggle(instance, _snapshot);
      _focusServer(instance);
      _checksChanged();
      return null;
    }
    if (after(serverHitPrefix) case final String instance) {
      _activateServerRow(instance);
      return null;
    }
    if (after(sortHitPrefix) case final String name) {
      _sortBy(MonitorSort.values.asNameMap()[name]);
      return null;
    }
    if (after(consoleTabHitPrefix) case final String name) {
      _showTab(ConsoleTab.values.asNameMap()[name]);
      return null;
    }
    if (after(suggestionHitPrefix) case final String index) {
      _prompt.suggestion = int.parse(index);
      return _handlePrompt(const TermEvent(TermEventKind.enter));
    }
    if (after(rangeHitPrefix) case final String minutes) {
      _layout.range = Duration(minutes: int.parse(minutes));
      return null;
    }
    if (pressSpaceMenu(_layout.space, id)) return null;
    if (after(keyHitPrefix) case final String name) {
      return _handleEvent(TermEvent(TermEventKind.values.byName(name)));
    }
    if (AppTab.forHit(id) case final AppTab tab) return _switchTo(tab);
    if (_openMenu(id)) return null;
    if (bulkActionForId(id) case final InstanceBulkAction action) {
      return _act(action, _selection.targets(_snapshot));
    }
    switch (id) {
      case activityHitId:
        _openActivity();
      case commandsHitId:
        _openPalette();
      case shortcutsHitId:
        _openPalette(help: true);
      case promptHitId:
        if (_prompt.mode != PromptMode.slash) {
          _prompt.open(PromptMode.slash, text: '/');
        }
      case consoleBodyHitId:
        _focusConsole();
      case consoleEndHitId:
        _view?.toEnd();
      case consoleZoomHitId:
        _toggleZoom();
      case consoleWrapHitId:
        _toggleWrap();
      case consoleCopyHitId:
        _copy(_view?.copyLines() ?? const <String>[]);
      case consoleFindHitId:
        _openFind();
      case consoleSendHitId:
        _focusConsole();
      case sortReverseHitId:
        _list.reversed = !_list.reversed;
        _relist();
      case quitHitId:
        return const MonitorQuit();
      case detailBackHitId:
        if (_consoleFocused) _leaveConsole();
        _back();
      case filterHitId:
        _openFilter();
      case updateHitId:
        return _updateAction();
      case selectAllHitId:
        _selection.toggleAll(_snapshot);
        _checksChanged();
      case clearSelectionHitId:
        _selection.clear();
        _checksChanged();
      case actStartHitId:
        return _act(InstanceBulkAction.start, <String>[?_actionTarget()]);
      case actStopHitId:
        return _act(InstanceBulkAction.stop, <String>[?_actionTarget()]);
      case actRestartHitId:
        return _act(InstanceBulkAction.restart, <String>[?_actionTarget()]);
      case actConsoleHitId:
        return _runInstanceAction(InstanceModalAction.console);
      case actDetailHitId:
        _enterDetail();
      case actMoreHitId:
        _openInstanceModal(_actionTarget());
      case wsNewHitId:
        return _runWorkspaceAction(WorkspaceModalAction.newInstance);
      case wsBuildsHitId:
        return _runWorkspaceAction(WorkspaceModalAction.pullBuilds);
      case wsProjectsHitId:
        return _runWorkspaceAction(WorkspaceModalAction.projects);
      case wsTuningHitId:
        return _runWorkspaceAction(WorkspaceModalAction.buildTuning);
      case wsConsumerHitId:
        // The one hand-off that still ends the session: a new profile means
        // a new sampler and a new trend store.
        return _groupedLocal ? null : const MonitorSwitchConsumer();
      case wsConsolesHitId:
        return _openConsoles();
      case wsConnectHitId:
        return _runWorkspaceAction(WorkspaceModalAction.connect);
      case wsMoreHitId:
        _openMenu(workspaceMenuHitId);
      case attentionHitId:
        return _handleAction(MonitorAction.attention);
      case serverVersionsHitId:
        _openVersions();
      case serverListHitId:
        _toggleList();
    }
    return null;
  }

  /// A click on a server row focuses it and gives the keys back to the list;
  /// a click on the focused row opens its card.
  void _activateServerRow(String instance) {
    if (!_snapshot.instances.contains(instance)) return;
    final bool opens =
        _selectedInstance == instance && !_consoleFocused ||
        _groupedLocal && !fitsStackedDashboard(_lastColumns, _lastLines);
    if (_consoleFocused) _leaveConsole();
    _focusServer(instance);
    if (opens) _openInstanceModal(instance);
  }

  void _showTab(ConsoleTab? tab) {
    if (tab != null) _view?.tab = tab;
  }

  void _openVersions() {
    if (_detailMode ||
        _snapshot.view != MonitorView.local ||
        newServerDialog == null) {
      return;
    }
    _clearPointer();
    _newServer = newServerDialog!(_markDirty, place: _newServerPlace)
      ..showSoftware(_actionTarget());
  }

  /// The machine in focus while it answers, else this computer.
  String? get _newServerPlace {
    final MonitorMachine? machine = _fleet.addedMachineFor(
      _actionTarget() ?? '',
    );
    return machine != null && machine.online ? machine.id : null;
  }

  Future<MonitorResult?> _runMachineAction(
    MachineAction action,
    String id,
  ) async {
    final Future<void> Function(MachineAction, String)? run = machineAction;
    if (run == null) return null;
    if (action == MachineAction.connect) {
      unawaited(_connectMachine(() => run(action, id)));
      return null;
    }
    final bool invalidated = await _suspended(() => run(action, id));
    return invalidated ? const MonitorSwitchConsumer() : null;
  }

  /// A machine that is off answers after seconds, so nothing waits for it.
  Future<void> _connectMachine(Future<void> Function() connect) async {
    try {
      await connect();
    } catch (error) {
      _report(projectErrorText(error));
    }
    _kickRefresh(queue: true);
  }

  Future<void> _resumeBuilds() async {
    if (!_groupedLocal || _detailMode) return;
    final String? message = await resumeBuilds?.call();
    if (message == null) return;
    _report(message);
    _kickRefresh(queue: true);
  }

  // --- servers ---------------------------------------------------------------

  /// Runs [action] on those of [targets] that can take it. Deleting, force
  /// stopping several and anything with [ask] names them first and waits for
  /// yes.
  Future<MonitorResult?> _act(
    InstanceBulkAction action,
    List<String> targets, {
    bool ask = false,
  }) async {
    final List<String> ready = <String>[
      for (final String id in targets)
        if (_refusal(action, id) == null) id,
    ];
    if (ready.isEmpty) {
      if (targets.length == 1) {
        final String id = targets.single;
        _showNotice('${_fleet.displayNameFor(id)}: ${_refusal(action, id)}');
      } else if (targets.isNotEmpty) {
        _showNotice(instanceBulkOutcome(action, 0, skipped: targets.length));
      }
      return null;
    }
    if (monitorBulkPrompts(_fleet.view, action)) {
      final MonitorSnapshot fleet = _fleet;
      final bool invalidated = await _suspended(
        () => ready.length == 1
            ? instanceAction(
                ready.single,
                action == InstanceBulkAction.delete
                    ? InstanceModalAction.delete
                    : InstanceModalAction.reinstall,
              )
            : bulkAction(ready, action, fleet),
      );
      return invalidated ? const MonitorSwitchConsumer() : null;
    }
    if (ask ||
        action == InstanceBulkAction.delete ||
        action == InstanceBulkAction.forceStop && ready.length > 1) {
      _askFirst(action, targets, ready);
    } else {
      _launch(action, ready);
    }
    return null;
  }

  /// Why [action] cannot run on [id] now, null when it can.
  String? _refusal(InstanceBulkAction action, String id) {
    if (_pending(id)) return 'busy';
    if (monitorBulkEligible(_fleet, id, action)) return null;
    final RuntimeState? state = _latestFor(id)?.state;
    return _fleet.operationBlockReasonFor(id) ??
        (state == null
            ? 'state unknown'
            : instanceBulkSkipReason(
                action,
                state,
                locked: _fleet.flagsFor(id).locked,
              )) ??
        'unavailable';
  }

  void _askFirst(
    InstanceBulkAction action,
    List<String> targets,
    List<String> ready,
  ) {
    _clearPointer();
    final int count = ready.length;
    final String label = action.label;
    _confirm = MonitorConfirm(
      title: count == 1
          ? '$label ${_fleet.displayNameFor(ready.single)}'
          : '$label $count servers',
      action: count == 1 ? label : '$label $count',
      rows: <ConfirmRow>[
        for (final String id in ready)
          (
            name: _fleet.displayNameFor(id),
            detail: _latestFor(id)?.state.name ?? '',
            skipped: false,
          ),
        for (final String id in targets)
          if (!ready.contains(id))
            (
              name: _fleet.displayNameFor(id),
              detail: 'skipped, ${_refusal(action, id)}',
              skipped: true,
            ),
      ],
      run: () => _launch(action, <String>[
        for (final String id in ready)
          if (!_pending(id)) id,
      ]),
    );
  }

  void _launch(InstanceBulkAction action, List<String> targets) {
    if (targets.isEmpty) return;
    final MonitorCommand? command = MonitorCommand.forBulk(action);
    if (targets.length == 1 && command != null) {
      return _startCommand(targets.single, command);
    }
    unawaited(
      bulkAction(targets, action, _fleet).then<void>(
        (_) {},
        onError: (Object error) =>
            _report('Failed · ${error is StateError ? error.message : error}'),
      ),
    );
  }

  void _startCommand(String target, MonitorCommand command) => operations.start(
    <String, String>{target: command.label},
    () => runCommand(target, command),
  );

  Future<MonitorResult?> _runInstanceAction(
    InstanceModalAction action, {
    String? instance,
  }) async {
    final String? target = instance ?? _actionTarget();
    if (target == null || _pending(target)) return null;
    final bool remote = _snapshot.view == MonitorView.remote;
    final MonitorCommand? command = MonitorCommand.forButton(
      action,
      remote: remote,
    );
    final String? blocked = _fleet.operationBlockReasonFor(target);
    if (blocked != null &&
        (!remote || command != null || action == InstanceModalAction.console)) {
      _showNotice('${_fleet.displayNameFor(target)}: $blocked');
      return null;
    }
    if (command != null) {
      _startCommand(target, command);
      return null;
    }
    if (action == InstanceModalAction.delete && !remote) {
      return _act(InstanceBulkAction.delete, <String>[target]);
    }
    final bool invalidated = await _suspended(
      () => instanceAction(target, action),
    );
    return invalidated ? const MonitorSwitchConsumer() : null;
  }

  Future<MonitorResult?> _runWorkspaceAction(
    WorkspaceModalAction action,
  ) async {
    switch (action) {
      case WorkspaceModalAction.startAll:
        return _act(
          InstanceBulkAction.start,
          _snapshot.instances,
          ask: _fleet.machines.isNotEmpty,
        );
      case WorkspaceModalAction.stopAll:
        return _act(InstanceBulkAction.stop, _snapshot.instances, ask: true);
      case WorkspaceModalAction.wipe when operations.busy:
        _showNotice('Wait for the current server actions to finish');
        return null;
      case WorkspaceModalAction.newInstance when newServerDialog != null:
        _clearPointer();
        _newServer = newServerDialog!(_markDirty, place: _newServerPlace);
        return null;
      default:
        break;
    }
    final String? target = action == WorkspaceModalAction.newInstance
        ? null
        : _actionTarget();
    AppTab? left;
    final bool invalidated = await _suspended(
      () async => left = await workspaceAction(action, target),
    );
    if (invalidated) return const MonitorSwitchConsumer();
    return left == null ? null : _switchTo(left!);
  }

  Future<MonitorResult?> _openConsoles() async {
    final Future<void> Function(String? instance)? attach = attachConsoles;
    if (attach == null) return null;
    final String? target = _actionTarget();
    final bool invalidated = await _suspended(() => attach(target));
    return invalidated ? const MonitorSwitchConsumer() : null;
  }

  // --- console ---------------------------------------------------------------

  void _send(String command) {
    final List<String> targets = <String>[
      for (final String id in _sendTargets)
        if (_live(id)) id,
    ];
    if (targets.isEmpty) {
      final String? target = _actionTarget();
      if (target != null) {
        _showNotice('${_fleet.displayNameFor(target)} is not running');
      }
      return;
    }
    _view?.toEnd();
    _consoles.completion(_consoleTarget)?.rememberCommand(command);
    unawaited(_sendTo(targets, command));
  }

  Future<void> _sendTo(List<String> targets, String command) async {
    final List<String> failures = <String>[];
    await Future.wait(<Future<void>>[
      for (final String id in targets)
        sendCommand(id, command).then<void>(
          (_) {},
          onError: (Object error) => failures.add(
            '${_fleet.displayNameFor(id)}: '
            '${error is StateError ? error.message : error}',
          ),
        ),
    ]);
    if (failures.isNotEmpty) {
      _report('Failed · ${failures.join(' · ')}');
    } else if (targets.length > 1) {
      _report('Sent $command to ${targets.length} servers');
    }
  }

  void _copy(List<String> lines) {
    if (lines.isEmpty) return;
    unawaited(
      _clipboard.copy(lines.join('\n')).then((String? sequence) {
        if (sequence != null) stdout.write(sequence);
        _showNotice(
          'Copied ${lines.length} ${lines.length == 1 ? 'line' : 'lines'}',
        );
      }),
    );
  }

  MonitorResult? _updateAction() {
    final MonitorUpdate? updater = update;
    if (updater == null) return null;
    switch (updater.state) {
      case MonitorUpdateState.available:
        return const MonitorUpdateRequested();
      case MonitorUpdateState.development:
        _showNotice('Development build · update with ./start.sh');
      case MonitorUpdateState.unsupported:
        _showNotice('No release for this platform');
      case MonitorUpdateState.checking:
        _showNotice('Checking for updates');
      default:
        unawaited(
          updater.check().then((_) {
            if (updater.state == MonitorUpdateState.current) {
              _showNotice('Up to date');
            }
            if (updater.state == MonitorUpdateState.failed) {
              _showNotice('Update check failed · u retry');
            }
            _markDirty();
          }),
        );
    }
    return null;
  }
}
