part of 'monitor_model.dart';

/// A full-width server list above the selected server and its controls.
/// Each control registers its painted cells in the existing mouse map.
final class _StackedDashboard {
  _StackedDashboard(
    this.snapshot,
    this.theme,
    this.columns,
    this.lines, {
    required this.listHidden,
    required this.space,
    required this.selected,
    required this.checked,
    required this.hovered,
    required this.pressed,
    required this.controls,
  });

  final MonitorSnapshot snapshot;
  final MonitorTheme theme;
  final int columns, lines;
  final bool listHidden;
  final SpaceBackground space;
  final String? selected, hovered, pressed;
  final Set<String> checked;
  final MonitorControls controls;
  final hits = <MonitorHitbox>[];
  late final inset = columns < 104 ? 2 : 3;
  late final width = columns - 2 * inset;
  late final footerHeight = lines >= 26 ? 3 : 2;
  late final body = List.filled(lines - footerHeight, '');
  late final backgrounds = List.filled(body.length, theme.canvas);
  late final ConsolePane? console = selected == null ? null : controls.console;
  bool get focused => console?.focused ?? false;
  bool get zoomed => console?.zoomed ?? false;
  late final idle =
      checked.isEmpty &&
      selected != null &&
      (snapshot.latestFor(selected!)?.state ?? RuntimeState.stopped) ==
          RuntimeState.stopped;
  late final barHeight = zoomed || selected == null && checked.isEmpty
      ? 0
      : lines >= 24 && theme.panel.isNotEmpty
      ? 3
      : 1;
  late final foot = body.length - 1 - barHeight;
  late final int inspectorTop;
  final dividers = <int>{};
  int? nebulaTop;
  late final glyphs = theme.glyphs;
  bool get remote => snapshot.view == MonitorView.remote;
  String get panelName => monitorPlainText(
    snapshot.consumerName,
  ).replaceFirst(RegExp(r'^remote:'), '');
  String get strong => '${theme.bold}${theme.textStrong}';
  String get dot => glyphs.isAscii ? ' / ' : '  ·  ';
  String paint(String text, String tone) => theme.paint(text, tone);
  String fit(String text, int size) =>
      Ansi.padVisible(Ansi.ellipsize(text, size, glyphs.ellipsis), size);
  String rule(int size) => paint(glyphs.frameH * size, theme.divider);
  String pair(String a, String b, int size) {
    final tail = Ansi.clipVisible(b, size);
    return fit(a, size - Ansi.visibleLength(tail)) + tail;
  }

  bool hot(String id) => hovered == id || pressed == id;

  void hit(
    String id,
    int y,
    int x,
    int size, [
    MonitorHitKind kind = MonitorHitKind.button,
  ]) {
    hits.add(
      MonitorHitbox(id: id, row: y, colStart: x, colEnd: x + size, kind: kind),
    );
  }

  void hitSpans(List<ButtonSpan> spans, int y, int x) {
    for (final ButtonSpan span in spans) {
      hit(span.id, y, x + span.colStart, span.colEnd - span.colStart);
    }
  }

  MonitorFrame render({
    required int tick,
    required DateTime now,
    required DateTime clock,
    required Duration range,
    required MonitorRollup rollup,
    required String? notice,
    required String? update,
    required bool checking,
  }) {
    final header = _navigation(rollup);
    inspectorTop = listHidden || zoomed ? header : _servers(header);
    final instance = selected;
    if (instance == null) {
      if (controls.filtered) {
        body[inspectorTop + 1] = paint('No server matches', theme.muted);
      } else {
        _creation();
      }
    } else {
      _inspector(instance, now, range);
    }
    if (barHeight > 0) _controls();
    final rows = [for (int y = 0; y < body.length; y++) _framedRow(y, header)];
    final margin = ' ' * inset;
    for (final row in [
      '$margin${_promptRow(notice, update ?? '', checking)}$margin',
      if (footerHeight == 3) '$margin${rule(width)}$margin',
      _footer(clock),
    ]) {
      rows.add(theme.surface(row, theme.canvas));
    }
    final open = overlaySuggestions(
      rows: rows,
      hitboxes: hits,
      prompt: controls.prompt,
      bottom: body.length,
      inset: inset,
      columns: columns,
      theme: theme,
      hot: hovered,
    );
    if (space.active(theme)) {
      return NebulaFrame(
        NebulaLayer(
          rows,
          columns,
          theme,
          openTop: nebulaTop,
          openBottom: math.min(foot, open),
          space: space,
          bodies: spaceBodies(snapshot, theme, focused: selected),
        ),
        hitboxes: hits,
        tick: tick < 0 ? 0 : tick,
      );
    }
    return MonitorFrame(rows: rows, hitboxes: hits);
  }

  // The line that takes typing. Without focus it carries what just happened.
  String _promptRow(String? notice, String update, bool checking) {
    final y = body.length;
    final chips = layoutChips(
      buttons: [
        if (update.isNotEmpty)
          ButtonSpec(
            id: updateHitId,
            label: Ansi.ellipsize(update, columns ~/ 3, glyphs.ellipsis),
            enabled: !checking,
          ),
        if (NebulaLayer.supported(theme))
          const ButtonSpec(id: SpaceBackground.id, label: 'Space', menu: true),
      ],
      width: width * 3 ~/ 5,
      theme: theme,
      hoveredId: hovered,
      pressedId: pressed,
    );
    final suffix = chips.row;
    final controlsStart = columns - inset - Ansi.visibleLength(suffix);
    hitSpans(chips.spans, y, controlsStart);
    final warning = snapshot.captureError;
    final failed = notice?.startsWith('Failed · ') == true;
    final message = monitorPlainText(
      notice ??
          (warning != null
              ? 'METRICS ${snapshot.lastSuccessfulCapture == null ? 'UNAVAILABLE' : 'STALE'}  $warning'
              : snapshot.networkTopologyStale
              ? 'Network topology stale'
              : ''),
    );
    final tone = failed
        ? theme.danger
        : notice == null && (warning != null || snapshot.networkTopologyStale)
        ? theme.warn
        : theme.muted;
    final room = controlsStart - inset - 2;
    final prompt = controls.prompt;
    final String line;
    if (prompt != null && prompt.active) {
      // A command being typed keeps most of the row.
      final aside = notice == null
          ? ''
          : Ansi.ellipsize(message, room ~/ 3, glyphs.ellipsis);
      final asideWidth = Ansi.visibleLength(aside);
      line =
          Ansi.padVisible(
            renderPromptLine(
              prompt: prompt,
              theme: theme,
              width: room - asideWidth - (aside.isEmpty ? 0 : 2),
              label: controls.promptLabel,
            ),
            room - asideWidth,
          ) +
          paint(aside, tone);
      if (failed) hit(activityHitId, y, inset + room - asideWidth, asideWidth);
    } else if (message.isNotEmpty) {
      line = paint(message, tone);
      hit(failed ? activityHitId : promptHitId, y, inset, room);
    } else {
      final slash = paint('/', hot(promptHitId) ? theme.accent : strong);
      line =
          paint(glyphs.isAscii ? '> ' : '❯ ', theme.faint) +
          slash +
          paint(' Commands', theme.muted) +
          (selected == null
              ? ''
              : '   ${paint(glyphs.isAscii ? 'Right' : '→', strong)}${paint(' Console', theme.muted)}');
      final int hints = math.min(room, Ansi.visibleLength(line));
      hit(promptHitId, y, inset, hints);
      final String news = Ansi.ellipsize(
        this.news,
        math.max(0, room - hints - 3),
        glyphs.ellipsis,
      );
      if (news.isNotEmpty) {
        final bool issue = news.startsWith('!');
        final String target = issue ? attentionHitId : wsProjectsHitId;
        hit(target, y, inset + hints + 3, Ansi.visibleLength(news));
        return pair(
          '$line   ${paint(news, hot(target)
              ? theme.accent
              : issue
              ? theme.warn
              : theme.muted)}',
          '  $suffix',
          width,
        );
      }
    }
    return pair(line, '  $suffix', width);
  }

  // Use the existing gutters for the frame so mouse columns never shift.
  String _framedRow(int y, int top) {
    final inner = fit(body[y], width);
    if (y < top || y > foot) {
      final pad = ' ' * inset;
      return theme.surface(pad + inner + pad, backgrounds[y]);
    }
    final pad = ' ' * (inset - 2);
    final side = paint(glyphs.frameV, theme.divider);
    final leftSide = y == top ? paint(glyphs.frameTl, theme.divider) : side;
    final rightSide = y == top ? paint(glyphs.frameTr, theme.divider) : side;
    final section = dividers.contains(y);
    if (section || y == foot) {
      final bottom = y == foot;
      final left = bottom
          ? glyphs.frameBl
          : y == top
          ? glyphs.frameTl
          : glyphs.isAscii
          ? '+'
          : '├';
      final right = bottom
          ? glyphs.frameBr
          : y == top
          ? glyphs.frameTr
          : glyphs.isAscii
          ? '+'
          : '┤';
      return theme.surface(
        pad +
            paint(left + glyphs.frameH * (width + 2) + right, theme.divider) +
            pad,
        theme.canvas,
      );
    }
    final line = theme.surface(' $inner ', backgrounds[y]);
    return theme.surface('$pad$leftSide$line$rightSide$pad', theme.canvas);
  }

  /// Build news the Projects tab has no room for.
  String news = '';

  int _navigation(MonitorRollup rollup) {
    final builds = splitProjectNews(snapshot.projectSummary);
    final populated = snapshot.instances.isNotEmpty || controls.total > 0;
    final sampled = snapshot.instances.any(
      (id) => snapshot.latestFor(id) != null,
    );
    final header = renderAppHeader(
      active: remote ? AppTab.remote : AppTab.local,
      width: width,
      tall: lines >= 30,
      theme: theme,
      summary: [
        if (sampled) '${rollup.up}/${rollup.total} up',
        if (sampled && rollup.anyPlayers)
          '${rollup.players} ${rollup.players == 1 ? 'player' : 'players'}',
      ].join(dot),
      projectsBadge: builds.badge,
      projectsTone: builds.issue ? theme.warn : null,
      controls: [
        if (!remote)
          const ButtonSpec(
            id: serverVersionsHitId,
            label: 'Versions',
            shortcut: 'V',
          ),
        const ButtonSpec(id: viewMenuHitId, label: 'View', menu: true),
        const ButtonSpec(
          id: workspaceMenuHitId,
          label: 'Workspace',
          shortcut: 'w',
          menu: true,
        ),
        if (populated)
          ButtonSpec(
            id: wsNewHitId,
            label: columns < 90 ? 'New' : 'New server',
            shortcut: 'n',
          ),
      ],
      primaryId: wsNewHitId,
      essential: populated ? 3 : 2,
      hoveredId: hovered,
      pressedId: pressed,
    );
    news = header.badged
        ? builds.rest
        : monitorPlainText(snapshot.projectSummary ?? '');
    final height = header.rows.length;
    for (final (y, row) in header.rows.indexed) {
      body[y] = row;
    }
    for (final span in header.spans) {
      hits.add(
        MonitorHitbox(
          id: span.id,
          row: height ~/ 2,
          height: height,
          colStart: inset + span.colStart,
          colEnd: inset + span.colEnd,
          kind: MonitorHitKind.button,
        ),
      );
    }
    return height;
  }

  // Keep identity and state at every width. Optional columns enter only
  // when they leave enough space to distinguish similarly named servers.
  late final hasLiveServers = snapshot.instances.any((id) {
    final sample = snapshot.latestFor(id);
    return sample != null && sample.state != RuntimeState.stopped;
  });
  late final fields = _nameRoom(_fields(tight: false)) >= _longestName
      ? _fields(tight: false)
      : _fields(tight: true);

  List<(String, int)> _fields({required bool tight}) => <(String, int)>[
    if (!remote) ('Type', tight ? 11 : 12),
    ('State', columns < 70 ? 11 : (tight ? 12 : 14)),
    ('Port', columns < 70 || tight ? 7 : 9),
    if (columns >= 88) ('Version', tight ? _longestVersion + 2 : 16),
    if (!remote && columns >= 134) ('Content', tight ? 10 : 11),
    if (hasLiveServers && columns >= 76) ('Players', tight ? 9 : 11),
    if (hasLiveServers && columns >= 100) ('CPU', tight ? 8 : 10),
    if (hasLiveServers && columns >= 116) ('Memory', tight ? 9 : 12),
    if (!remote) ('Primary', columns < 70 ? 3 : 7),
  ];

  int _nameRoom(List<(String, int)> fields) =>
      width - fields.fold<int>(0, (sum, f) => sum + f.$2);

  // The marker, the checkbox and a gap share the name's column.
  late final int _longestName = snapshot.instances.fold(
    0,
    (int longest, String id) =>
        math.max(longest, Ansi.visibleLength(snapshot.nameFor(id)) + 7),
  );
  late final int _longestVersion = snapshot.instances
      .fold(
        7,
        (int longest, String id) =>
            math.max(longest, snapshot.latestFor(id)?.version?.length ?? 0),
      )
      .clamp(7, 14);
  late final nameWidth = _nameRoom(fields);
  String _tableLine(String name, String Function(String) cell) =>
      fit(name, nameWidth) + fields.map((f) => fit(cell(f.$1), f.$2)).join();

  // One column of the marker keeps the focused row readable without color.
  late final markerWidth = theme.depth == ColorDepth.none ? 2 : 0;
  late final checks = columns >= 70 || checked.isNotEmpty;

  /// The rows of the list: the servers by their place in it, each machine's
  /// after its heading.
  late final List<(MonitorMachine?, int)> entries = <(MonitorMachine?, int)>[
    if (snapshot.machines.isEmpty)
      for (int i = 0; i < snapshot.instances.length; i++) (null, i)
    else
      for (final MonitorMachine machine in snapshot.machines)
        ...() {
          final List<(MonitorMachine?, int)> servers = <(MonitorMachine?, int)>[
            for (final (int i, String id) in snapshot.instances.indexed)
              if (snapshot.machineFor(id) == machine) (null, i),
          ];
          return <(MonitorMachine?, int)>[
            if (servers.isNotEmpty || !controls.filtered) (machine, -1),
            ...servers,
          ];
        }(),
  ];

  int _servers(int top) {
    final names = snapshot.instances;
    final view = controls.list;
    if (entries.isEmpty && !controls.filtered) return top;
    int slots = console != null && lines < 30 ? lines ~/ 4 : lines ~/ 3;
    final free = foot + 1 - top;
    // An idle server leaves its panel empty, and a console wants the room.
    if (idle && !focused) slots = math.max(slots, free - 9);
    if (focused) slots = math.min(slots, math.max(3, lines ~/ 6));
    slots = slots.clamp(1, math.max(1, free - 6));
    final int focus = selected == null
        ? 0
        : entries.indexWhere(
            ((MonitorMachine?, int) entry) =>
                entry.$2 == names.indexOf(selected!),
          );
    // The first server of a machine brings its heading along.
    final bool leads = slots > 1 && focus > 0 && entries[focus - 1].$1 != null;
    final int start = entries.isEmpty
        ? 0
        : (view?.top ?? 0).clamp(
            math.max(0, focus - slots + 1),
            leads ? focus - 1 : focus,
          );
    view?.top = start;
    final List<(MonitorMachine?, int)> shown = entries
        .skip(start)
        .take(slots)
        .toList();
    _heading(
      top,
      shown
          .map(((MonitorMachine?, int) entry) => entry.$2)
          .where((i) => i >= 0),
      machine: switch (shown.firstOrNull) {
        (null, final int index) => snapshot.machineFor(names[index])?.name,
        _ => null,
      },
    );
    int y = top + 1;
    for (final (MonitorMachine? machine, int index) in shown) {
      if (machine == null) {
        _server(names[index], y++, index);
      } else {
        _machine(machine, y++);
      }
    }
    return y;
  }

  /// A machine's heading: its name, then its servers or what keeps it away
  /// in the columns from State on.
  void _machine(MonitorMachine machine, int y) {
    final String id = '$machineHitPrefix${machine.id}';
    final bool added = machine.id != localMachine;
    final int lead =
        nameWidth +
        fields
            .takeWhile(((String, int) field) => field.$1 != 'State')
            .fold<int>(0, (int sum, (String, int) field) => sum + field.$2);
    final String? problem = machine.problem;
    final String status = machine.online
        ? '${machine.running}/${machine.servers} up'
        : machine.status;
    body[y] =
        fit(
          paint(
            monitorPlainText(machine.name),
            added && hot(id) ? theme.accent : strong,
          ),
          lead,
        ) +
        paint(
          fit(status, math.min(width - lead, _stateWidth)),
          machine.online || machine.status == 'connecting'
              ? theme.muted
              : theme.warn,
        ) +
        (problem == null
            ? ''
            : paint(
                fit(
                  monitorPlainText(problem),
                  math.max(0, width - lead - _stateWidth),
                ),
                machine.online ? theme.warn : theme.muted,
              ));
    backgrounds[y] = theme.canvas;
    if (added) hit(id, y, inset, width);
  }

  int get _stateWidth =>
      fields.firstWhere(((String, int) field) => field.$1 == 'State').$2;

  /// The column titles. [machine] is the one whose heading scrolled away.
  void _heading(int y, Iterable<int> shown, {String? machine}) {
    final names = snapshot.instances;
    final view = controls.list;
    int x = inset + markerWidth;
    String lead = ' ' * markerWidth;
    if (checks) {
      final all = names.isNotEmpty && checked.length == names.length;
      final mark = all
          ? '[x] '
          : checked.isEmpty
          ? '[ ] '
          : '[-] ';
      lead += paint(
        mark,
        hot(selectAllHitId) || checked.isNotEmpty ? theme.accent : theme.faint,
      );
      hit(selectAllHitId, y, x, 3, MonitorHitKind.checkbox);
      x += 4;
    }
    String title(MonitorSort? sort, String label) {
      final arrow = sort == null || view == null || view.sort != sort
          ? ''
          : sort == MonitorSort.platform && !view.reversed
          ? ''
          : view.reversed
          ? ' ${glyphs.moreAbove}'
          : ' ${glyphs.moreBelow}';
      final active = arrow.isNotEmpty;
      final id = '$sortHitPrefix${sort?.name}';
      return paint(
        '$label$arrow',
        sort != null && view != null && hot(id)
            ? theme.accent
            : active
            ? theme.text
            : theme.muted,
      );
    }

    final name = remote ? panelName : monitorPlainText(machine ?? 'Server');
    String heading = lead + title(MonitorSort.name, name);
    if (view != null) {
      hit('$sortHitPrefix${MonitorSort.name.name}', y, x, name.length + 2);
    }
    if (controls.filtered) {
      final chip = paint(
        '   "${monitorPlainText(view!.filter.trim())}" ${names.length}/${controls.total}',
        hot(filterHitId) ? '${theme.bold}${theme.accent}' : theme.accent,
      );
      final at = Ansi.visibleLength(heading);
      heading = fit(heading + chip, nameWidth);
      hit(filterHitId, y, inset + at + 2, math.max(0, nameWidth - at - 2));
    } else if (shown.isNotEmpty && shown.length < names.length) {
      final String range =
          ' ${shown.first + 1}-${shown.last + 1}/${names.length} ';
      if (machine == null ||
          Ansi.visibleLength(heading) + range.length <= nameWidth) {
        heading = pair(heading, paint(range, theme.muted), nameWidth);
      }
    }
    int columnX = inset + nameWidth;
    body[y] =
        fit(heading, nameWidth) +
        fields.map((field) {
          final (label, size) = field;
          final sort = view == null || label.isEmpty
              ? null
              : MonitorSort.forColumn(label);
          if (sort != null) {
            hit('$sortHitPrefix${sort.name}', y, columnX, label.length + 2);
          }
          columnX += size;
          return fit(
            label == 'Primary' && columns < 70
                ? paint(' P', theme.muted)
                : title(sort, label),
            size,
          );
        }).join();
    backgrounds[y] = theme.listRowAlternate;
  }

  // Names often share a project prefix and differ only in version or purpose.
  String _serverName(String instance, int room) {
    final name = snapshot.nameFor(instance);
    final length = Ansi.visibleLength(name);
    if (length <= room) return Ansi.padVisible(name, room);
    final tail = (room - 1) ~/ 2;
    return Ansi.clipVisible(name, room - tail - 1) +
        glyphs.ellipsis +
        Ansi.skipPlainColumns(name, length - tail);
  }

  void _server(String instance, int y, int index) {
    final id = '$serverHitPrefix$instance';
    final check = '$serverCheckHitPrefix$instance';
    final primary = '$primaryHitPrefix$instance';
    final focus = instance == selected;
    final bool reachable = snapshot.reachable(instance);
    final sample = snapshot.lastKnownFor(instance);
    final prefix =
        (markerWidth == 0
            ? ''
            : focus
            ? '> '
            : '  ') +
        (checks
            ? paint(
                checked.contains(instance) ? '[x] ' : '[ ] ',
                hot(check) || checked.contains(instance)
                    ? theme.accent
                    : theme.faint,
              )
            : '');
    final label = paint(
      _serverName(instance, nameWidth - 1 - Ansi.visibleLength(prefix)),
      focus
          ? strong
          : hot(id)
          ? theme.textStrong
          : theme.text,
    );
    final isPrimary = snapshot.isPrimary(instance);
    final diamond = isPrimary ? glyphs.latest : (glyphs.isAscii ? '-' : '◇');
    final live =
        reachable && sample != null && sample.state != RuntimeState.stopped;
    final row = _tableLine('$prefix$label', (field) {
      switch (field) {
        case 'Type':
          return monitorConsumerTag(snapshot.consumerFor(instance), theme);
        case 'State':
          final pending = snapshot.pending[instance];
          if (pending != null) {
            return paint(pending, '${theme.bold}${theme.warn}');
          }
          if (!reachable) {
            final String status = snapshot.machineFor(instance)!.status;
            return paint(
              status == MonitorMachine.offlineStatus ? status : glyphs.dash,
              theme.faint,
            );
          }
          if (sample?.state == RuntimeState.stopped) {
            return paint(glyphs.bulletOff, theme.muted);
          }
          return paint(
            monitorStateText(sample),
            sample == null ? theme.faint : theme.statusTone(sample.state),
          );
        case 'Primary':
          return paint(
            columns < 70 ? ' $diamond' : '  $diamond',
            isPrimary || hot(primary) ? theme.accent : theme.faint,
          );
        default:
          final value = switch (field) {
            'Port' => sample?.port?.toString(),
            'Version' =>
              sample?.version == null
                  ? null
                  : monitorPlainText(sample!.version!),
            'Content' =>
              sample == null
                  ? null
                  : snapshot.flagsFor(instance).isolated
                  ? 'Isolated'
                  : 'Shared',
            'Players' => live ? monitorPlayersText(sample, theme) : null,
            'CPU' =>
              live && sample.cpuPercent != null
                  ? formatCpuPercent(sample.cpuPercent)
                  : null,
            'Memory' =>
              live && sample.rssBytes != null
                  ? formatBytes(sample.rssBytes)
                  : null,
            _ => null,
          };
          if (!live && const {'Players', 'CPU', 'Memory'}.contains(field)) {
            return '';
          }
          return paint(
            value ?? glyphs.dash,
            focus ? theme.textStrong : theme.muted,
          );
      }
    });
    body[y] = row;
    backgrounds[y] = focus
        ? theme.selectionBar
        : theme.hoverBar.isNotEmpty && hot(id) || hot(check) || hot(primary)
        ? theme.hoverBar
        : index.isOdd
        ? theme.listRow
        : theme.listRowAlternate;
    hit(id, y, inset, width, MonitorHitKind.serverRow);
    if (checks) {
      hit(check, y, inset + markerWidth, 3, MonitorHitKind.checkbox);
    }
    if (!remote) {
      final size = fields.last.$2;
      hit(primary, y, inset + width - size, size, MonitorHitKind.checkbox);
    }
  }

  void _creation() {
    final title = remote
        ? snapshot.unavailable
              ? 'Connect a Pterodactyl panel'
              : 'No remote servers'
        : 'Create your first server';
    final error = remote ? snapshot.captureError : null;
    int y = inspectorTop + 1;
    body[y++] = paint(title, strong);
    if (error != null) body[y++] = paint(monitorPlainText(error), theme.warn);
    y++;
    final bool offline = remote && snapshot.unavailable;
    final chips = layoutChips(
      buttons: [
        if (!offline)
          const ButtonSpec(id: wsNewHitId, label: 'New server', shortcut: 'n'),
        if (remote)
          const ButtonSpec(
            id: wsConnectHitId,
            label: 'Connection',
            shortcut: 'c',
          ),
      ],
      width: width,
      theme: theme,
      hoveredId: hovered,
      pressedId: pressed,
      primaryId: offline ? wsConnectHitId : wsNewHitId,
    );
    body[y] = chips.row;
    hitSpans(chips.spans, y, inset);
    nebulaTop = y + 1;
  }

  void _inspector(String id, DateTime now, Duration range) {
    final bottom = foot;
    final sample = snapshot.latestFor(id);
    final live = sample != null && sample.state != RuntimeState.stopped;
    final name = snapshot.displayNameFor(id);
    final pending = snapshot.pending[id];
    final state = pending ?? monitorStateText(sample);
    final summary = [
      if ((listHidden || zoomed || columns < 88) && sample?.version != null)
        monitorPlainText(sample!.version!),
      if ((listHidden || zoomed) && sample?.port != null) '${sample!.port}',
      if (live && sample.uptimeSeconds != null)
        formatCompactDuration(Duration(seconds: sample.uptimeSeconds!)),
    ].join(dot);
    final details = selectedMetadataText(
      snapshot: snapshot,
      instance: id,
      width: width,
    ).toList();
    final space = bottom - inspectorTop;
    final roomy = space >= 30 && details.length <= 3;
    int row = inspectorTop;
    if (listHidden || zoomed) {
      body[row++] = pair(
        paint(name, strong),
        paint(
              '   $state',
              pending == null ? theme.muted : '${theme.bold}${theme.warn}',
            ) +
            paint('   $summary', theme.muted),
        width,
      );
    }
    if (zoomed) {
      _console(row, bottom);
      return;
    }
    if (row < bottom) dividers.add(row++);
    if (!live) {
      for (final line in details) {
        if (row >= bottom - 1 || focused) break;
        body[row++] = paint(
          line,
          line.startsWith('BLOCKED') ? theme.warn : theme.muted,
        );
      }
      if (sample == null && snapshot.reachable(id) && row < bottom - 1) {
        body[row++] = paint(
          'Waiting for the first reading${glyphs.ellipsis}',
          theme.muted,
        );
      }
      if (focused) {
        _console(row, bottom);
      } else if (sample != null && row < bottom) {
        nebulaTop = row;
      }
      return;
    }
    if (space >= 18 && !focused) row++;
    for (final detail in details) {
      if (row >= bottom - 1 ||
          focused && detail.startsWith('BLOCKED') == false) {
        break;
      }
      final split = detail.indexOf(' ');
      final label = split <= 0 ? '' : detail.substring(0, split);
      final value = split <= 0 ? detail : detail.substring(split + 1);
      final aligned = 13 + Ansi.visibleLength(value) <= width;
      body[row++] = detail.startsWith('BLOCKED')
          ? paint(detail, theme.warn)
          : split <= 0
          ? paint(detail, theme.text)
          : paint(aligned ? label.padRight(13) : '$label ', theme.muted) +
                paint(value, theme.textStrong);
    }
    if (roomy && details.isNotEmpty && !focused) dividers.add(row++);
    final history = snapshot.historyFor(id);
    final unit = preferredNetworkRateUnit(history);
    final rx = networkRxRate(sample, unit);
    final tx = networkTxRate(sample, unit);
    final memory = [
      formatBytes(sample.rssBytes),
      if (sample.memoryLimitBytes != null) formatBytes(sample.memoryLimitBytes),
    ].join('/');
    final metrics = [
      if (sample.tps != null) ('TPS', monitorTpsText(sample.tps, theme)),
      if (sample.rssBytes != null) ('Memory', memory),
      if (sample.players != null)
        ('Players', monitorPlayersText(sample, theme)),
      if (unit != null)
        (
          unit == NetworkRateUnit.bytesPerSecond ? 'Net (B/s)' : 'Net (pps)',
          rx == null && tx == null
              ? theme.glyphs.dash
              : [
                  if (rx != null) '${formatCompactNumber(rx)} in',
                  if (tx != null) '${formatCompactNumber(tx)} out',
                ].join(' '),
        ),
    ];
    if (metrics.isNotEmpty && bottom - row >= 3) {
      final cell = width ~/ metrics.length;
      for (final values in [false, true]) {
        body[row++] = [
          for (final metric in metrics)
            fit(
              paint(
                values ? metric.$2 : metric.$1,
                values ? strong : theme.muted,
              ),
              cell,
            ),
        ].join();
        if (roomy && !focused) row++;
      }
    } else if (bottom - row == 2 && metrics.isNotEmpty) {
      body[row++] = paint(
        [for (final metric in metrics) '${metric.$1} ${metric.$2}'].join('   '),
        theme.muted,
      );
    }
    if (bottom - row >= 10 && !roomy && !focused) row++;
    if (roomy && !focused) {
      dividers.add(row++);
      row++;
    }
    final start = chartWindowStart(history: history, now: now, range: range);
    double? peak;
    final points = <ChartPoint>[];
    for (final value in history) {
      if (value.ts.isBefore(start) || value.ts.isAfter(now)) continue;
      final cpu = value.cpuPercent;
      if (cpu != null && cpu.isFinite && (peak == null || cpu > peak)) {
        peak = cpu;
      }
      points.add(ChartPoint(ts: value.ts, value: cpu));
    }
    final chip = ButtonSpec(
      id: rangeHitId,
      label: rangeLabel(range),
      shortcut: 'r',
      menu: true,
    );
    final chipSize = chipWidth(chip, theme);
    body[row] = pair(
      paint('CPU   ', strong) +
          paint(
            formatCpuPercent(sample.cpuPercent),
            '${theme.bold}${theme.accent}',
          ) +
          (peak == null
              ? ''
              : paint('    peak ${formatCpuPercent(peak)}', theme.muted)) +
          (!listHidden &&
                  summary.isNotEmpty &&
                  width >= 54 + Ansi.visibleLength(summary)
              ? paint('    $summary', theme.muted)
              : ''),
      renderChip(chip, theme, state: buttonStateFor(chip, hovered, pressed)),
      width,
    );
    hit(
      rangeHitId,
      row,
      inset + width - chipSize,
      chipSize,
      MonitorHitKind.rangeChip,
    );
    row += roomy && !focused ? 2 : 1;
    // The console gets what the chart does not need, and most of the panel
    // while it is being read.
    final remaining = bottom - row;
    final reserve = console == null
        ? 0
        : focused
        ? math.max(20, remaining * 2 ~/ 3)
        : roomy
        ? math.max(9, remaining * 3 ~/ 5)
        : remaining >= 12
        ? remaining * 3 ~/ 5
        : remaining;
    final graphRows = (remaining - reserve).clamp(0, 10);
    if (graphRows >= 3) {
      for (final line in renderBrailleChart(
        series: [ChartSeries(label: 'CPU', points: points)],
        width: width,
        height: graphRows,
        start: start,
        end: now,
        theme: theme,
        forcedLow: 0,
        trace: true,
      )) {
        body[row++] = line;
      }
    }
    if (console == null || row >= bottom - 2) return;
    dividers.add(row++);
    _console(row, bottom);
  }

  void _console(int top, int bottom) {
    final pane = console;
    if (pane == null || bottom - top < 2) return;
    final render = renderConsolePane(
      pane: pane,
      width: width,
      height: bottom - top,
      top: top,
      left: inset,
      theme: theme,
      hot: hovered,
      lit: pressed,
    );
    for (final (index, row) in render.rows.indexed) {
      body[top + index] = row;
      backgrounds[top + index] = render.backgrounds[index];
    }
    hits.addAll(render.hitboxes);
  }

  /// The controls keep their places. One that cannot act is dimmed.
  void _controls() {
    final bool bulk = checked.isNotEmpty;
    final List<Control> all = bulk
        ? [for (final b in _bulkButtons(snapshot, checked)) (_tone(b.id), b)]
        : _serverControls(selected!);
    final int split = all.length - 2;
    final rows = layoutControls(
      left: all.sublist(0, split),
      right: all.sublist(split),
      label: bulk ? '${checked.length} checked' : '',
      width: width,
      theme: theme,
      tall: barHeight == 3,
      hoveredId: hovered,
      pressedId: pressed,
    );
    for (final (int index, ButtonRowRender row) in rows.indexed) {
      body[foot + 1 + index] = row.row;
      hitSpans(row.spans, foot + 1 + index, inset);
    }
  }

  static ControlTone _tone(String id) => switch (id) {
    actStartHitId || bulkStartHitId => ControlTone.go,
    actRestartHitId || bulkRestartHitId => ControlTone.caution,
    actStopHitId || bulkStopHitId || bulkDeleteHitId => ControlTone.stop,
    _ => ControlTone.plain,
  };

  List<Control> _serverControls(String id) {
    final MetricSample? sample = snapshot.latestFor(id);
    final bool busy = snapshot.pending.containsKey(id);
    final bool free =
        sample != null && !busy && snapshot.operationBlockReasonFor(id) == null;
    final bool live = sample != null && sample.state != RuntimeState.stopped;
    Control control(
      String id,
      String shortcut,
      String label, {
      bool enabled = true,
    }) => (
      _tone(id),
      ButtonSpec(id: id, label: label, shortcut: shortcut, enabled: enabled),
    );
    return [
      control(actStartHitId, 's', 'Start', enabled: free && !live),
      control(actStopHitId, 'S', 'Stop', enabled: free && live),
      control(actRestartHitId, 'R', 'Restart', enabled: free && live),
      control(actConsoleHitId, 'O', 'Console', enabled: free && live),
      if (busy && !controls.stoppable)
        control(actDetailHitId, 'd', 'Details')
      else
        control(actMoreHitId, glyphs.isAscii ? 'Enter' : '↵', 'Actions'),
    ];
  }

  /// Keys and what they do now, each one a button. The one under the pointer
  /// fills the columns around it, so nothing moves.
  String _footer(DateTime clock) {
    final time =
        '${clock.hour.toString().padLeft(2, '0')}:${clock.minute.toString().padLeft(2, '0')}';
    final gap = columns >= 120
        ? 3
        : columns < 66
        ? 1
        : 2;
    final List<KeyHint> items =
        promptHints(
          prompt: controls.prompt,
          console: console,
          leave: 'Servers',
          glyphs: glyphs,
        ) ??
        [
          if (remote)
            ('c', columns < 66 ? 'Connect' : 'Connection', wsConnectHitId),
          if (columns >= 72 && snapshot.instances.isNotEmpty)
            ('f', 'Filter', filterHitId),
          ('Ctrl+K', 'Commands', commandsHitId),
          ('?', 'Keys', shortcutsHitId),
          ('q', 'Quit', quitHitId),
        ];
    final hints = layoutHints(
      hints: items,
      width: columns - inset,
      theme: theme,
      hotId: hovered ?? pressed,
      indent: inset,
      gap: gap,
    );
    hitSpans(hints.spans, lines - 1, 0);
    final room = columns - inset - 2 - time.length;
    return Ansi.visibleLength(hints.row) <= room
        ? '${pair(hints.row, paint(time, theme.muted), columns - inset)}${' ' * inset}'
        : fit(hints.row, columns);
  }
}
