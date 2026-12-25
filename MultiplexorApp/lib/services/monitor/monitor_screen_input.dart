part of 'monitor_screen.dart';

/// Keys and pointer: who gets an event, and what it means there.
extension _MonitorInput on MonitorScreen {
  Future<MonitorResult?> _handleEvent(TermEvent event) async {
    if (event.kind == TermEventKind.control && event.char == 'l') {
      _repaint();
      return null;
    }
    final CommandPalette? palette = _palette;
    if (palette != null) {
      final String? id = palette.handle(event);
      if (!palette.closed) return null;
      _palette = null;
      _clearPointer();
      return id == null ? null : _dispatchCommand(id);
    }
    final PopupMenu? popup = _popup;
    if (popup != null) return _handleMenu(popup, event);
    final MonitorConfirm? confirm = _confirm;
    if (confirm != null) {
      final bool? answer = confirm.handle(event, _hitboxes);
      if (answer == null) return null;
      _confirm = null;
      _clearPointer();
      if (answer) confirm.run();
      return null;
    }
    final NewServerDialog? dialog = _newServer;
    if (dialog != null) {
      final NewServerResult result = dialog.handle(event, _hitboxes);
      if (result == NewServerResult.pending) return null;
      _newServer = null;
      _clearPointer();
      if (result == NewServerResult.cancel) return null;
      if (result == NewServerResult.move) {
        _newServer = newServerDialog!(
          _markDirty,
          place: dialog.place,
          type: dialog.type,
        );
        if (dialog.comparesSoftware) _newServer!.showSoftware();
        return null;
      }
      final bool invalidated = await _suspended(
        () => dialog.create(dialog.draft),
      );
      return invalidated ? const MonitorSwitchConsumer() : null;
    }
    _clampSelection();
    switch (event.kind) {
      case TermEventKind.mouseMove:
        if (event.button == 3) _hovers = true;
        if (event.button == 0 && _dragId != null) {
          _dragTo(event);
        } else {
          _hoveredId = _hitAt(event);
          if (_modalButtonIds().contains(_hoveredId)) {
            _modalSelectedId = _hoveredId;
          }
        }
        return null;
      case TermEventKind.mouseDown:
        _handleMouseDown(event);
        return null;
      case TermEventKind.mouseUp:
        return _handleMouseUp(event);
      default:
        _hoveredId = null;
    }
    if (_modal != null) return _handleModalKeyboard(event);
    if (event.kind == TermEventKind.wheelUp ||
        event.kind == TermEventKind.wheelDown) {
      _handleWheel(event);
      return null;
    }
    if (_prompt.active) return _handlePrompt(event);
    return _handleAction(
      monitorActionForEvent(event, groupedLocal: _groupedLocal),
    );
  }

  /// Draws every cell again, for a terminal something else wrote to.
  void _repaint() {
    _last = null;
    _forceFull = true;
    _incrementalCharactersSinceFullFrame = 0;
    _geometry.reset();
    _clearPointer();
  }

  // --- prompt ----------------------------------------------------------------

  void _focusConsole() {
    if (_consoleTarget == null && _selectedInstance == null) return;
    _consoleFocused = true;
    _view?.clearSelection();
    if (_prompt.mode != PromptMode.console) _prompt.open(PromptMode.console);
  }

  void _leaveConsole() {
    _consoleFocused = false;
    _zoomed = false;
    _prompt.close();
  }

  void _toggleZoom() {
    _zoomed = !_zoomed;
    if (_zoomed && !_consoleFocused) _focusConsole();
  }

  void _openFind([String text = '']) {
    if (_view == null) return;
    _consoleFocused = true;
    _prompt.open(PromptMode.find, text: text);
    _view?.find(text);
  }

  void _openFilter() {
    if (_detailMode || _fleet.instances.isEmpty) return;
    _leaveConsole();
    _prompt.open(PromptMode.filter, text: _list.filter);
  }

  void _setFilter(String text) {
    _list
      ..filter = text
      ..top = 0;
    _relist();
  }

  /// Who receives a typed command: the checked servers that run, or the one
  /// on screen.
  List<String> get _sendTargets {
    final List<String> running = <String>[
      if (!_detailMode)
        for (final String id in _selection.targets(_snapshot))
          if (_live(id)) id,
    ];
    return running.isNotEmpty ? running : <String>[?_actionTarget()];
  }

  bool _live(String id) {
    final RuntimeState? state = _latestFor(id)?.state;
    return state != null && state != RuntimeState.stopped;
  }

  String get _promptLabel {
    if (_detailMode || _selection.isEmpty) return '';
    final int count = switch (_prompt.mode) {
      PromptMode.slash => _selection.checked.length,
      PromptMode.console => _sendTargets.length,
      _ => 0,
    };
    return switch (count) {
      0 => '',
      1 => _snapshot.displayNameFor(
        _prompt.mode == PromptMode.slash
            ? _selection.checked.first
            : _sendTargets.first,
      ),
      _ => '$count servers',
    };
  }

  Future<MonitorResult?> _handlePrompt(TermEvent event) async {
    final PromptMode mode = _prompt.mode!;
    switch (event.kind) {
      case TermEventKind.ctrlK:
        _openPalette();
        return null;
      case TermEventKind.control when event.char == 'o':
        if (_consoleTarget != null) _toggleZoom();
        return null;
      case TermEventKind.control when event.char == 'f':
        _openFind(mode == PromptMode.find ? _prompt.text : '');
        return null;
      case TermEventKind.escape
          when mode == PromptMode.console && _prompt.text.isEmpty:
        if (_view?.hasSelection == true) {
          _view!.clearSelection();
        } else if (_zoomed) {
          _zoomed = false;
        } else {
          _leaveConsole();
        }
        return null;
      default:
        break;
    }
    _prompt.completion = _consoles.completion(_consoleTarget);
    switch (_prompt.handle(event)) {
      case PromptEvent.handled:
        return null;
      case PromptEvent.changed:
        if (mode == PromptMode.find) _view?.find(_prompt.text);
        if (mode == PromptMode.filter) _setFilter(_prompt.text);
        return null;
      case PromptEvent.closed:
        switch (mode) {
          case PromptMode.console:
            _leaveConsole();
          case PromptMode.find:
            _view?.find('');
            _focusConsole();
          case PromptMode.filter:
            _setFilter('');
          case PromptMode.slash:
            break;
        }
        return null;
      case PromptEvent.submitted:
        final String text = _prompt.submitted;
        switch (mode) {
          case PromptMode.console:
            _send(text);
          case PromptMode.find:
            _view?.nextMatch(1);
          case PromptMode.filter:
            _prompt.close();
          case PromptMode.slash:
            return _runSlash(text);
        }
        return null;
      case PromptEvent.ignored:
        _handleConsoleKey(mode, event);
        return null;
    }
  }

  /// Keys the prompt has no use for scroll the console, step through matches
  /// or move the list the filter narrows.
  void _handleConsoleKey(PromptMode mode, TermEvent event) {
    final ConsoleView? view = _view;
    final int up = event.kind == TermEventKind.arrowUp ? 1 : -1;
    switch (event.kind) {
      case TermEventKind.arrowUp || TermEventKind.arrowDown:
        if (event.alt || mode == PromptMode.filter) {
          _moveSelection(-up);
        } else if (mode == PromptMode.find) {
          view?.nextMatch(up);
        } else {
          view?.scroll(up);
        }
      case TermEventKind.pageUp:
        view?.page(1);
      case TermEventKind.pageDown:
        view?.page(-1);
      case TermEventKind.home:
        view?.toStart();
      case TermEventKind.end:
        view?.toEnd();
      case TermEventKind.tab when mode == PromptMode.console && view != null:
        final List<ConsoleTab> tabs = view.tabs;
        view.tab =
            tabs[(tabs.indexOf(view.tab) + (event.shift ? -1 : 1)) %
                tabs.length];
      case TermEventKind.arrowLeft when mode == PromptMode.console:
        _leaveConsole();
      default:
        break;
    }
  }

  // --- pointer ---------------------------------------------------------------

  /// The id of the region under [event]'s pointer, or null when it is over
  /// nothing clickable. Terminal coordinates are 1-based and hitboxes are
  /// 0-based, which is the whole of the conversion.
  String? _hitAt(TermEvent event) =>
      hitTest(_hitboxes, row: event.row - 1, col: event.col - 1);

  MonitorHitbox? _box(String id) =>
      _hitboxes.where((MonitorHitbox box) => box.id == id).firstOrNull;

  /// Arms the region under the pointer. Nothing runs on the way down: an
  /// action fires only when the button comes back up over the same region,
  /// so a press that slides off is a press the user took back. The console
  /// is the exception, where a press starts a selection or moves the bar.
  void _handleMouseDown(TermEvent event) {
    _dragId = null;
    if (event.button != 0) {
      _pressedId = null;
      if (event.button == 2 && _modal == null) _openContext(event);
      return;
    }
    final String? id = _hitAt(event);
    _hoveredId = id;
    _pressedId = id;
    if (id == consoleBodyHitId || id == consoleBarHitId) {
      _dragId = id;
      _dragRow = event.row - 1;
      _dragged = false;
      if (id == consoleBarHitId) _seek(event);
    }
    if (_modal != null &&
        _hitboxes.any(
          (MonitorHitbox hitbox) =>
              hitbox.kind == MonitorHitKind.button && hitbox.id == id,
        )) {
      _modalSelectedId = id;
    }
  }

  void _seek(TermEvent event) {
    final MonitorHitbox? bar = _box(consoleBarHitId);
    if (bar == null) return;
    _view?.seek((event.row - 1 - bar.top) / (bar.height - 1).clamp(1, 1 << 20));
  }

  void _dragTo(TermEvent event) {
    if (_dragId == consoleBarHitId) return _seek(event);
    final MonitorHitbox? body = _box(consoleBodyHitId);
    final ConsoleView? view = _view;
    final int row = event.row - 1;
    if (body == null || view == null || !_dragged && row == _dragRow) return;
    if (!_dragged) {
      _dragged = true;
      view.selectRow(_dragRow - body.top);
    }
    // Past an edge the console scrolls under the pointer.
    if (row < body.top) view.scroll(1);
    if (row >= body.top + body.height) view.scroll(-1);
    view.selectRow((row - body.top).clamp(0, body.height - 1), extend: true);
  }

  /// Releases the armed region, and activates it when the pointer came back
  /// up over the same one.
  Future<MonitorResult?> _handleMouseUp(TermEvent event) async {
    final String? pressed = _pressedId;
    final String? dragged = _dragId;
    _pressedId = null;
    _dragId = null;
    final String? id = _hitAt(event);
    // Without motion reports nothing would clear the light after a click.
    _hoveredId = _hovers ? id : null;
    if (dragged == consoleBodyHitId && _dragged) {
      _copy(_view?.copyLines() ?? const <String>[]);
      return null;
    }
    final String? target = monitorReleaseTarget(
      pressedId: pressed,
      releasedId: id,
      primaryButton: event.button == 0,
    );
    if (target == null) return null;
    final InstanceModal? modal = _modal;
    return modal == null
        ? _activateBase(target)
        : _activateModal(modal, target);
  }

  /// The wheel moves the focus over the server list and scrolls the console
  /// everywhere else.
  void _handleWheel(TermEvent event) {
    final int up = event.kind == TermEventKind.wheelUp ? 1 : -1;
    if (_prompt.suggestions.isNotEmpty) {
      _prompt.suggestion = (_prompt.suggestion - up).clamp(
        0,
        _prompt.suggestions.length - 1,
      );
    } else if (!_detailMode && _overList(event)) {
      _moveSelection(-up);
    } else {
      _view?.scroll(up * _wheelRows);
    }
  }

  /// The list reaches one row past its hitboxes at each end: a clipped list
  /// spends it on a `+N more` marker, which is no click target.
  bool _overList(TermEvent event) {
    final int row = event.row - 1;
    final int column = event.col - 1;
    int? top;
    int bottom = 0;
    int left = 0;
    int right = 0;
    for (final MonitorHitbox box in _hitboxes) {
      if (box.kind != MonitorHitKind.serverRow &&
          box.kind != MonitorHitKind.listArea) {
        continue;
      }
      if (top == null) {
        (top, bottom, left, right) = (
          box.row,
          box.row,
          box.colStart,
          box.colEnd,
        );
        continue;
      }
      if (box.row < top) top = box.row;
      if (box.row > bottom) bottom = box.row;
      if (box.colStart < left) left = box.colStart;
      if (box.colEnd > right) right = box.colEnd;
    }
    return top != null &&
        row >= top - 1 &&
        row <= bottom + 1 &&
        column >= left &&
        column < right;
  }

  // --- cards -----------------------------------------------------------------

  /// Keyboard and wheel handling while a card is open. A card's own hotkeys
  /// win, and no action behind it can fire.
  Future<MonitorResult?> _handleModalKeyboard(TermEvent event) async {
    final InstanceModal? modal = _modal;
    if (modal == null) {
      return null;
    }
    final ModalMove? move = switch (event.kind) {
      TermEventKind.arrowUp || TermEventKind.wheelUp => ModalMove.up,
      TermEventKind.arrowDown || TermEventKind.wheelDown => ModalMove.down,
      TermEventKind.arrowLeft => ModalMove.left,
      TermEventKind.arrowRight => ModalMove.right,
      _ => null,
    };
    if (move != null) {
      _modalSelectedId = moveModalSelection(
        _modalKeyboardGrid,
        _modalSelectedId,
        move,
      );
      _clearPointer();
      return null;
    }
    switch (event.kind) {
      case TermEventKind.escape || TermEventKind.ctrlC:
        _closeModal();
      case TermEventKind.enter:
        return _activateModal(modal, cardSelectHitId);
      case TermEventKind.tab:
        final List<String> ids = _modalButtonIds();
        if (ids.isEmpty) return null;
        final int index = ids.indexOf(_modalSelectedId ?? ids.first);
        _modalSelectedId = ids[(index + (event.shift ? -1 : 1)) % ids.length];
      case TermEventKind.delete:
        final String id = instanceModalHitId(InstanceModalAction.delete);
        return _box(id) == null ? null : _activateModal(modal, id);
      case TermEventKind.char:
        final String? id = modalActionIdForHotkey(_hitboxes, event.char);
        if (id != null) {
          _modalSelectedId = id;
          return _activateModal(modal, id);
        }
        if (event.char == 'q') _closeModal();
      default:
        break;
    }
    return null;
  }

  List<String> _modalButtonIds() => _modalKeyboardGrid
      .where((MonitorHitbox hitbox) => hitbox.kind == MonitorHitKind.button)
      .map((MonitorHitbox hitbox) => hitbox.id)
      .toList(growable: false);

  /// Activation inside a modal card: a button runs its action, the card
  /// itself swallows the click, and anything outside the card dismisses.
  ///
  /// Dismiss the card and keep its original target even if the list moved.
  Future<MonitorResult?> _activateModal(InstanceModal modal, String id) async {
    switch (id) {
      case modalScrimHitId || cardBackHitId:
        _closeModal();
        return null;
      case cardSelectHitId:
        final List<String> ids = _modalButtonIds();
        final String? selected = ids.contains(_modalSelectedId)
            ? _modalSelectedId
            : ids.firstOrNull;
        return selected == null ? null : _activateModal(modal, selected);
      case actDetailHitId:
        _closeModal();
        _enterDetail();
        return null;
    }
    final InstanceModalAction? action = instanceModalActionForId(id);
    if (action == null) return null;
    _closeModal();
    return _runInstanceAction(action, instance: modal.instance);
  }

  void _openInstanceModal(String? instance) {
    if (instance == null || instance.isEmpty) return;
    if (_pending(instance)) {
      if (operations.canStop(instance)) _openServerMenu(instance);
      return;
    }
    _modal = InstanceModal(instance);
    _modalSelectedId =
        _latestFor(instance)?.state == RuntimeState.running &&
            _snapshot.operationBlockReasonFor(instance) == null
        ? instanceModalHitId(InstanceModalAction.console)
        : null;
    _clearPointer();
  }

  void _closeModal() {
    _modal = null;
    _modalSelectedId = null;
    _clearPointer();
  }
}
