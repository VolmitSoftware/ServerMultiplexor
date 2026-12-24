part of 'monitor_screen.dart';

/// The command search, the cards of text and the `/` commands.
extension _MonitorCommands on MonitorScreen {
  void _openActivity() {
    _clearPointer();
    final MonitorActivity activity = _layout.activity;
    _palette = CommandPalette.text(
      title: 'Activity',
      lines: activity.isEmpty
          ? const <PaletteLine>[(text: 'Nothing yet', failed: false)]
          : activity.lines,
    );
  }

  List<PaletteEntry> _commands({required bool help}) =>
      help ? _shortcuts() : _searchable();

  List<PaletteEntry> _shortcuts() {
    final bool remote = _tab == AppTab.remote;
    PaletteEntry move(String label, String key) =>
        PaletteEntry('', label, key, 'Move');
    PaletteEntry server(String label, String key) =>
        PaletteEntry('', label, key, 'Servers');
    PaletteEntry console(String label, String key) =>
        PaletteEntry('', label, key, 'Console');
    PaletteEntry workspace(String label, String key) =>
        PaletteEntry('', label, key, 'Workspace');
    return <PaletteEntry>[
      move('Type a command', '/'),
      move('Search commands and servers', 'Ctrl+K'),
      move('Local, Remote, Projects', '1 2 3'),
      move('Next or previous tab', 'Tab Shift+Tab'),
      move('Back one level', 'Esc'),
      move('Quit', 'q'),
      if (!_detailMode) ...<PaletteEntry>[
        move('Move', '↑ ↓'),
        move('First or last server', 'Home End'),
        server('Check and move on', 'v'),
        server('Check while moving', 'Shift+↑ ↓'),
        server('Check or clear all', 'a'),
        server('Invert checks', 'i'),
        server('Clear checks', 'x'),
        server('Filter the list', 'f'),
        server('Sort the list', 'o'),
        server('Hide or show the list', 'h'),
      ],
      server('Start', 's'),
      server('Stop', 'S'),
      server('Restart', 'R'),
      server('Force stop', 'X'),
      server('Delete', 'Del'),
      if (!_detailMode) server('More for checked servers', 'b'),
      server('Server menu', 'm'),
      server('Server menu under the pointer', 'Right click'),
      server('Server card', 'Enter'),
      if (!_detailMode) server('Charts', 'd'),
      if (!remote && !_detailMode) server('Make primary', 'Space'),
      console('Type into the console', '→'),
      console('Scroll the console', 'PgUp PgDn'),
      console('Next console tab', 'Tab in console'),
      console('Next server from the console', 'Alt+↑ ↓'),
      console('Find in the console', 'Ctrl+F'),
      console('Full-size console', 'Ctrl+O'),
      console('Copy console lines', 'Drag'),
      console('Open the full terminal', 'O'),
      if (!remote) console('All consoles', 'g'),
      workspace('Chart range', 'r'),
      workspace('Activity', 'e'),
      if (!_detailMode) ...<PaletteEntry>[
        workspace('New server', 'n'),
        workspace('Workspace menu', 'w'),
        if (!remote) ...<PaletteEntry>[
          workspace('Server software versions', 'V'),
          workspace('Build and tuning', 'b'),
          workspace('Build issues', '!'),
          workspace('Resume builds', 'z'),
        ] else
          workspace('Connection', 'c'),
        workspace('Check for updates', 'u'),
      ],
      workspace('Redraw', 'Ctrl+L'),
    ];
  }

  /// Every row of every menu, and every server.
  List<PaletteEntry> _searchable() {
    final String? target = _actionTarget();
    final bool checked = !_selection.isEmpty && !_detailMode;
    Iterable<PaletteEntry> found(
      List<PopupItem> items,
      String group, [
      String setting = '',
    ]) sync* {
      for (final PopupItem item in items) {
        if (item.children.isNotEmpty) {
          yield* found(
            item.children,
            group,
            item.value.isEmpty ? '' : '${item.label}: ',
          );
        } else if (item.enabled && !item.danger) {
          yield PaletteEntry(
            item.id,
            '$setting${item.label}',
            // With servers checked these keys act on them instead.
            checked && group == 'Server' && 'sSR'.contains(item.key)
                ? ''
                : item.key,
            group,
          );
        }
      }
    }

    return <PaletteEntry>[
      if (checked)
        const PaletteEntry(bulkMoreHitId, 'Checked servers', 'b', 'Server'),
      if (target != null) ...<PaletteEntry>[
        if (!_pending(target))
          const PaletteEntry(actMoreHitId, 'Server card', 'Enter', 'Server'),
        ...found(_serverItems(target), 'Server'),
      ],
      ...found(_consoleItems(), 'Console'),
      if (!_detailMode) ...<PaletteEntry>[
        const PaletteEntry(wsNewHitId, 'New server', 'n', 'Workspace'),
        ...found(_workspaceItems(), 'Workspace'),
      ],
      if (_detailMode) ...<PaletteEntry>[
        ...found(rangeMenuItems(_layout.range), 'View', 'Chart range: '),
        const PaletteEntry(activityHitId, 'Activity', 'e', 'View'),
        const PaletteEntry(shortcutsHitId, 'Shortcuts', '?', 'View'),
      ] else
        ...found(_viewItems(), 'View'),
      for (final AppTab tab in AppTab.values)
        if (tab != _tab) PaletteEntry(tab.hitId, tab.label, tab.key, 'View'),
      if (!_detailMode)
        for (final String id in _snapshot.instances)
          PaletteEntry(
            '$serverHitPrefix$id',
            _snapshot.displayNameFor(id),
            _latestFor(id)?.state.name ?? '',
            'Go to',
          ),
    ];
  }

  void _openPalette({bool help = false}) {
    _clearPointer();
    _paletteTarget = _actionTarget();
    _palette = CommandPalette(
      _commands(help: help),
      title: help
          ? 'Shortcuts'
          : _paletteTarget == null
          ? 'Commands'
          : 'Commands / ${_snapshot.displayNameFor(_paletteTarget!)}',
      reference: help,
    );
  }

  Future<MonitorResult?> _dispatchCommand(String id) async {
    if (id.startsWith(serverHitPrefix)) {
      _focusServer(id.substring(serverHitPrefix.length));
      return null;
    }
    // A sweep can remove the focused server or change its eligible actions
    // while the search is open. Never transfer the command to its neighbour.
    if (_paletteTarget != _actionTarget() ||
        !_commands(help: false).any((PaletteEntry entry) => entry.id == id)) {
      _showNotice('Selection changed · choose the command again');
      return null;
    }
    return _runCommand(id, _paletteTarget);
  }

  // --- slash commands --------------------------------------------------------

  bool _slashAvailable(SlashCommand command) {
    final bool remote = _tab == AppTab.remote;
    return switch (command) {
      SlashCommand.backup ||
      SlashCommand.networks ||
      SlashCommand.builds ||
      SlashCommand.consoles ||
      SlashCommand.versions ||
      SlashCommand.remote => !remote,
      SlashCommand.local => remote,
      SlashCommand.log => !remote && _fleet.instances.isNotEmpty,
      SlashCommand.start ||
      SlashCommand.stop ||
      SlashCommand.restart ||
      SlashCommand.forcestop ||
      SlashCommand.delete ||
      SlashCommand.send ||
      SlashCommand.attach ||
      SlashCommand.details ||
      SlashCommand.actions ||
      SlashCommand.open ||
      SlashCommand.select ||
      SlashCommand.uncheck ||
      SlashCommand.filter ||
      SlashCommand.sort ||
      SlashCommand.console ||
      SlashCommand.warnings ||
      SlashCommand.errors ||
      SlashCommand.find ||
      SlashCommand.copy ||
      SlashCommand.wrap ||
      SlashCommand.zoom => _fleet.instances.isNotEmpty,
      SlashCommand.scene => NebulaLayer.supported(theme),
      SlashCommand.range ||
      SlashCommand.create ||
      SlashCommand.projects ||
      SlashCommand.activity ||
      SlashCommand.workspace ||
      SlashCommand.keys ||
      SlashCommand.quit => true,
    };
  }

  List<String> _slashChoices(SlashCommand command) => switch (command) {
    SlashCommand.sort => <String>[
      for (final MonitorSort sort in MonitorSort.values) sort.label,
    ],
    SlashCommand.range => <String>[
      for (final Duration range in monitorRanges) rangeLabel(range),
    ],
    SlashCommand.scene => <String>[
      for (final PopupItem item in spaceMenuItems(_layout.space))
        if (item.enabled) item.label.toLowerCase(),
    ],
    _ => const <String>[],
  };

  List<SlashSuggestion> _suggestions(String text) => slashSuggestions(
    text,
    snapshot: _snapshot,
    checked: _selection.checked,
    available: _slashAvailable,
    choices: _slashChoices,
  );

  Future<MonitorResult?> _runSlash(String text) async {
    final SlashCall call = parseSlash(text);
    final SlashCommand? command = call.command;
    if (call.name.isEmpty) return null;
    if (command == null || !_slashAvailable(command)) {
      // Minecraft players type the slash too.
      if (_consoleFocused && command == null) {
        final String line = text.trim().substring(1);
        _prompt.remember(line);
        _send(line);
      } else {
        _showNotice('Unknown command /${call.name}');
      }
      return null;
    }
    try {
      return await _slash(command, call.argument);
    } on FormatException catch (error) {
      _showNotice(error.message);
      return null;
    }
  }

  Future<MonitorResult?> _slash(SlashCommand command, String argument) async {
    List<String> servers() => slashTargets(
      argument,
      snapshot: _snapshot,
      checked: _detailMode ? const <String>{} : _selection.checked,
      focused: _actionTarget(),
    );
    String one() {
      final List<String> found = servers();
      if (found.length != 1) {
        throw const FormatException('Name one server');
      }
      _focusServer(found.single);
      return found.single;
    }

    String choice() => _slashChoices(command).firstWhere(
      (String choice) => choice == argument.toLowerCase(),
      orElse: () =>
          throw FormatException('Use ${_slashChoices(command).join(', ')}'),
    );

    switch (command) {
      case SlashCommand.start:
        return _act(InstanceBulkAction.start, servers());
      case SlashCommand.stop:
        return _act(InstanceBulkAction.stop, servers());
      case SlashCommand.restart:
        return _act(InstanceBulkAction.restart, servers());
      case SlashCommand.forcestop:
        return _act(InstanceBulkAction.forceStop, servers());
      case SlashCommand.delete:
        return _act(InstanceBulkAction.delete, servers());
      case SlashCommand.backup:
        return _act(InstanceBulkAction.backup, servers());
      case SlashCommand.send:
        if (argument.isEmpty) {
          _focusConsole();
        } else {
          _prompt.remember(argument);
          _send(argument);
        }
      case SlashCommand.attach:
        return _runInstanceAction(InstanceModalAction.console, instance: one());
      case SlashCommand.details:
        one();
        _enterDetail();
      case SlashCommand.actions:
        _openInstanceModal(one());
      case SlashCommand.open:
        return _runInstanceAction(InstanceModalAction.folder, instance: one());
      case SlashCommand.select:
      case SlashCommand.uncheck:
        _selection.set(servers(), checked: command == SlashCommand.select);
        _checksChanged();
      case SlashCommand.filter:
        if (argument.isEmpty) {
          _openFilter();
        } else {
          _setFilter(argument);
        }
      case SlashCommand.sort:
        _sortBy(argument.isEmpty ? null : MonitorSort.named(choice()));
      case SlashCommand.console:
      case SlashCommand.log:
      case SlashCommand.warnings:
      case SlashCommand.errors:
        _focusConsole();
        _showTab(ConsoleTab.values.asNameMap()[command.name]);
      case SlashCommand.find:
        _focusConsole();
        _openFind(argument);
      case SlashCommand.copy:
        _copy(_view?.copyLines() ?? const <String>[]);
      case SlashCommand.wrap:
        _toggleWrap();
      case SlashCommand.zoom:
        _toggleZoom();
      case SlashCommand.range:
        if (argument.isEmpty) {
          _layout.range = nextRange(_layout.range);
        } else {
          final String wanted = choice();
          _layout.range = monitorRanges.firstWhere(
            (Duration range) => rangeLabel(range) == wanted,
          );
        }
      case SlashCommand.scene:
        if (argument.isEmpty) {
          _layout.space.cycle();
        } else {
          final String wanted = choice();
          pressSpaceMenu(
            _layout.space,
            spaceMenuItems(_layout.space)
                .firstWhere(
                  (PopupItem item) => item.label.toLowerCase() == wanted,
                )
                .id,
          );
        }
      case SlashCommand.create:
        return _runWorkspaceAction(WorkspaceModalAction.newInstance);
      case SlashCommand.projects:
        return _runWorkspaceAction(WorkspaceModalAction.projects);
      case SlashCommand.builds:
        return _runWorkspaceAction(WorkspaceModalAction.pullBuilds);
      case SlashCommand.networks:
        return _runWorkspaceAction(WorkspaceModalAction.networks);
      case SlashCommand.consoles:
        return _openConsoles();
      case SlashCommand.versions:
        _openVersions();
      case SlashCommand.local:
        return _switchTo(AppTab.local);
      case SlashCommand.remote:
        return _switchTo(AppTab.remote);
      case SlashCommand.activity:
        _openActivity();
      case SlashCommand.workspace:
        _openMenu(workspaceMenuHitId);
      case SlashCommand.keys:
        _openPalette(help: true);
      case SlashCommand.quit:
        return const MonitorQuit();
    }
    return null;
  }
}
