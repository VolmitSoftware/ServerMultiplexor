part of 'monitor_model.dart';

/// A full-width server list above the selected server and its action bar.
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
  });

  final MonitorSnapshot snapshot;
  final MonitorTheme theme;
  final int columns, lines;
  final bool listHidden;
  final SpaceBackground space;
  final String? selected, hovered, pressed;
  final Set<String> checked;
  final hits = <MonitorHitbox>[];
  late final inset = columns < 104 ? 2 : 3;
  late final width = columns - 2 * inset;
  late final footerHeight = lines >= 26 ? 3 : 2;
  late final body = List.filled(lines - footerHeight, '');
  late final backgrounds = List.filled(body.length, theme.canvas);
  // An idle selection needs only the footer shortcut and the server row.
  late final idle =
      checked.isEmpty &&
      selected != null &&
      (snapshot.latestFor(selected!)?.state ?? RuntimeState.stopped) ==
          RuntimeState.stopped;
  late final actionTop = body.length - (idle ? 0 : 3);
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

  MonitorFrame render({
    required int tick,
    required DateTime now,
    required DateTime clock,
    required Duration range,
    required MonitorRollup rollup,
    required String? notice,
    required List<String>? logs,
    required String? update,
    required bool checking,
  }) {
    final header = _navigation(rollup);
    inspectorTop = listHidden ? header : _servers(header);
    final instance = selected;
    if (instance == null) {
      _creation();
    } else {
      _inspector(instance, now, range, logs);
    }
    if (!idle) _actions();
    final rows = [for (int y = 0; y < body.length; y++) _framedRow(y, header)];
    final warning = snapshot.captureError;
    final message =
        notice ??
        (warning != null
            ? 'METRICS ${snapshot.lastSuccessfulCapture == null ? 'UNAVAILABLE' : 'STALE'}  $warning'
            : snapshot.networkTopologyStale
            ? 'Network topology stale'
            : snapshot.projectSummary ?? '');
    final label = Ansi.ellipsize(update ?? '', columns ~/ 3, glyphs.ellipsis);
    final button = space.button(theme, hot: hot(SpaceBackground.id));
    final right = columns - inset;
    final buttonWidth = Ansi.visibleLength(button);
    if (button.isNotEmpty) {
      hit(
        SpaceBackground.id,
        body.length,
        right - buttonWidth,
        buttonWidth,
        MonitorHitKind.checkbox,
      );
    }
    final suffix = [
      if (label.isNotEmpty)
        paint(label, hot(updateHitId) ? strong : theme.faint),
      if (button.isNotEmpty) button,
    ].join('  ');
    final controlsStart = right - Ansi.visibleLength(suffix);
    final updateWidth = Ansi.visibleLength(label);
    if (label.isNotEmpty && !checking) {
      hit(updateHitId, body.length, controlsStart, updateWidth);
    }
    if (notice?.startsWith('Failed · ') == true) {
      hit(failureHitId, body.length, inset, controlsStart - inset - 2);
    }
    final status = pair(
      paint(
        monitorPlainText(message),
        notice?.startsWith('Failed · ') == true
            ? theme.danger
            : notice != null
            ? theme.muted
            : warning != null || snapshot.networkTopologyStale
            ? theme.warn
            : theme.muted,
      ),
      '  $suffix',
      width,
    );
    for (final row in [
      status,
      if (footerHeight == 3) rule(width),
      _footer(clock),
    ]) {
      rows.add(theme.surface(' ' * inset + row + ' ' * inset, theme.canvas));
    }
    if (space.active(theme)) {
      return NebulaFrame(
        NebulaLayer(
          rows,
          columns,
          theme,
          openTop: nebulaTop,
          openBottom: actionTop - 1,
        ),
        hitboxes: hits,
        tick: tick < 0 ? 0 : tick,
      );
    }
    return MonitorFrame(rows: rows, hitboxes: hits);
  }

  // Use the existing gutters for the frame so mouse columns never shift.
  String _framedRow(int y, int top) {
    final inner = fit(body[y], width);
    if (y < top || y >= actionTop) {
      final pad = ' ' * inset;
      return theme.surface(pad + inner + pad, backgrounds[y]);
    }
    final pad = ' ' * (inset - 2);
    final side = paint(glyphs.frameV, theme.divider);
    final leftSide = y == top ? paint(glyphs.frameTl, theme.divider) : side;
    final rightSide = y == top ? paint(glyphs.frameTr, theme.divider) : side;
    final section = dividers.contains(y);
    if (section || y == actionTop - 1) {
      final bottom = y == actionTop - 1;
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

  int _navigation(MonitorRollup rollup) {
    final height = lines >= 30 ? 3 : 1;
    final row = height ~/ 2;
    final accent = '${theme.bold}${theme.accent}';
    final brand = paint(columns < 80 ? 'MUX   ' : 'MULTIPLEXOR    ', accent);
    final inactive = hot(viewSwitchHitId) ? theme.accent : theme.muted;
    final local = paint('Local', remote ? inactive : strong);
    final panel = paint('Remote', remote ? strong : inactive);
    final tabs = '$brand$local    $panel';
    final populated = snapshot.instances.isNotEmpty;
    String control(String key, String label, String id, String tone) =>
        paint('$key ', accent) + paint('$label  ', hot(id) ? strong : tone);
    final toggle = listHidden ? 'Show' : 'Hide';
    final list = populated
        ? control(
            'h',
            columns < 62 ? toggle : '$toggle list',
            serverListHitId,
            theme.muted,
          )
        : '';
    final versions = remote
        ? ''
        : control('V', 'Versions', serverVersionsHitId, theme.text);
    final add = columns < 72 ? 'New' : 'New server';
    final addWidth = populated ? add.length + 6 : 0;
    final addX = inset + width - addWidth;
    final listX = addX - Ansi.visibleLength(list);
    final versionsX = listX - Ansi.visibleLength(versions);
    final players = rollup.anyPlayers && columns >= 100
        ? '    ${rollup.players} ${rollup.players == 1 ? 'player' : 'players'}'
        : '';
    final totals = paint(
      '   ${rollup.up}/${rollup.total} up$players    ',
      theme.muted,
    );
    final navWidth = width - addWidth;
    final suffix = versions + list;
    final summary =
        populated && Ansi.visibleLength(tabs + totals + suffix) <= navWidth
        ? totals
        : '';
    body[row] = pair(tabs, summary + suffix, navWidth);
    final tabX = inset + Ansi.visibleLength(brand);
    if (height == 3) {
      final start = tabX - inset + (remote ? 9 : 0);
      final length = remote ? 6 : 5;
      body[2] =
          rule(start) +
          paint(glyphs.frameH * length, theme.accent) +
          rule(width - start - length);
    }
    for (int y = 0; y < height; y++) {
      hit(viewSwitchHitId, y, tabX + (remote ? -1 : 8), remote ? 7 : 8);
      if (!remote) {
        hit(serverVersionsHitId, y, versionsX - 1, listX - versionsX);
      }
      if (populated) {
        if (y == row) {
          final style = hot(wsNewHitId)
              ? theme.selectionBar + theme.textStrong
              : theme.primaryButton;
          body[y] += paint('  + $add  ', theme.bold + style);
        }
        hit(serverListHitId, y, listX - 1, addX - listX);
        hit(wsNewHitId, y, addX, addWidth);
      }
    }
    return height;
  }

  // Keep identity and state at every width. Optional columns enter only
  // when they leave enough space to distinguish similarly named servers.
  late final hasLiveServers = snapshot.instances.any((id) {
    final sample = snapshot.latestFor(id);
    return sample != null && sample.state != RuntimeState.stopped;
  });
  late final fields = <(String, int)>[
    if (!remote) ('Type', 12),
    ('State', columns < 70 ? 11 : 14),
    ('Port', columns < 70 ? 7 : 9),
    if (columns >= 88) ('Version', 16),
    if (!remote && columns >= 134) ('Content', 11),
    if (hasLiveServers && columns >= 76) ('Players', 11),
    if (hasLiveServers && columns >= 100) ('CPU', 10),
    if (hasLiveServers && columns >= 116) ('Memory', 12),
    if (!remote) ('Primary', columns < 70 ? 3 : 7),
  ];
  late final nameWidth = width - fields.fold<int>(0, (sum, f) => sum + f.$2);
  String _tableLine(String name, String Function(String) cell) =>
      fit(name, nameWidth) + fields.map((f) => fit(cell(f.$1), f.$2)).join();

  int _servers(int top) {
    final names = snapshot.instances;
    if (names.isEmpty) return top;
    final slots = (lines ~/ 3).clamp(1, actionTop - top - 6);
    final focus = selected == null ? 0 : names.indexOf(selected!);
    final start = (focus - slots + 1).clamp(0, focus);
    final title = remote ? panelName : 'Server';
    final range = names.length > slots
        ? ' ${start + 1}-${start + slots}/${names.length}'
        : '';
    final heading = range.isEmpty
        ? checked.isEmpty
              ? title
              : '    $title'
        : pair(title, '$range ', nameWidth);
    body[top] = paint(
      _tableLine(
        heading,
        (label) => label == 'Primary' && columns < 70 ? ' P' : label,
      ),
      theme.muted,
    );
    backgrounds[top] = theme.alternateRow;
    int y = top + 1;
    for (int i = start; i < names.length && i < start + slots; i++) {
      _server(names[i], y++, i);
    }
    return y;
  }

  // Names often share a project prefix and differ only in version or purpose.
  String _serverName(String instance, int room) {
    final name = snapshot.displayNameFor(instance);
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
    final sample = snapshot.latestFor(instance);
    final prefix = checked.isNotEmpty
        ? paint(
            checked.contains(instance) ? '[x] ' : '[ ] ',
            hot(check) || checked.contains(instance)
                ? theme.accent
                : theme.faint,
          )
        : theme.depth == ColorDepth.none
        ? (focus ? '> ' : '  ')
        : '';
    final label = paint(
      _serverName(instance, nameWidth - 1 - Ansi.visibleLength(prefix)),
      focus
          ? strong
          : hot(id)
          ? theme.accent
          : theme.text,
    );
    final isPrimary = snapshot.isPrimary(instance);
    final diamond = isPrimary ? glyphs.latest : (glyphs.isAscii ? '-' : '◇');
    final live = sample != null && sample.state != RuntimeState.stopped;
    final row = _tableLine('$prefix$label', (field) {
      switch (field) {
        case 'Type':
          return monitorConsumerTag(snapshot.consumerFor(instance), theme);
        case 'State':
          final pending = snapshot.pending[instance];
          if (pending != null) {
            return paint(pending, '${theme.bold}${theme.warn}');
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
              snapshot.flagsFor(instance).isolated ? 'Isolated' : 'Shared',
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
        : index.isOdd
        ? theme.panel
        : theme.alternateRow;
    hit(id, y, inset, width, MonitorHitKind.serverRow);
    if (checked.isNotEmpty) hit(check, y, inset, 3, MonitorHitKind.checkbox);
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
    final hint = remote
        ? snapshot.captureError ??
              (snapshot.unavailable
                  ? 'Choose Connection to set up a panel.'
                  : 'Create the first server on this panel.')
        : 'Choose a platform to get started.';
    final room = actionTop - inspectorTop;
    final y = inspectorTop + room ~/ 3;
    body[y] = paint(title, strong);
    body[y + (room >= 5 ? 2 : 1)] = paint(monitorPlainText(hint), theme.muted);
  }

  void _inspector(String id, DateTime now, Duration range, List<String>? logs) {
    final bottom = actionTop - 1;
    final sample = snapshot.latestFor(id);
    final live = sample != null && sample.state != RuntimeState.stopped;
    final name = snapshot.displayNameFor(id);
    final pending = snapshot.pending[id];
    final state = pending ?? monitorStateText(sample);
    final summary = [
      if ((listHidden || columns < 88) && sample?.version != null)
        monitorPlainText(sample!.version!),
      if (listHidden && sample?.port != null) '${sample!.port}',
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
    if (listHidden) {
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
    if (!live) {
      for (final line in details) {
        if (row >= bottom - 1) break;
        body[row++] = paint(
          line,
          line.startsWith('BLOCKED') ? theme.warn : theme.muted,
        );
      }
      if (sample == null && row < bottom - 1) {
        body[row++] = paint(
          'Waiting for the first reading${glyphs.ellipsis}',
          theme.muted,
        );
      }
      if (row < bottom) dividers.add(row++);
      if (sample != null && row < bottom) nebulaTop = row;
      return;
    }
    if (space >= 4) dividers.add(row++);
    if (space >= 18) row++;
    for (final detail in details) {
      if (row >= bottom - 1) break;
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
    if (roomy && details.isNotEmpty) dividers.add(row++);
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
      if (unit != null && (rx != null || tx != null))
        (
          unit == NetworkRateUnit.bytesPerSecond ? 'Net (B/s)' : 'Net (pps)',
          [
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
        if (roomy) row++;
      }
    } else if (bottom - row == 2 && metrics.isNotEmpty) {
      body[row++] = paint(
        [for (final metric in metrics) '${metric.$1} ${metric.$2}'].join('   '),
        theme.muted,
      );
    }
    if (bottom - row >= 10 && !roomy) row++;
    if (roomy) {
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
    final label = 'r  ${rangeLabel(range)}';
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
                  width >= 50 + Ansi.visibleLength(summary)
              ? paint('    $summary', theme.muted)
              : ''),
      paint(label, hot(rangeHitId) ? theme.accent : theme.muted),
      width,
    );
    hit(
      rangeHitId,
      row,
      inset + width - label.length,
      label.length,
      MonitorHitKind.rangeChip,
    );
    row += roomy ? 2 : 1;
    // Keep the chart clear of the controls. Show a short log tail once
    // there is room for both the chart and a console heading.
    final remaining = bottom - row;
    final reserve = roomy
        ? 8
        : remaining >= 9
        ? (remaining ~/ 2).clamp(5, 9)
        : remaining >= 7 && !remote && (logs?.isNotEmpty ?? false)
        ? 4
        : remaining >= 4
        ? 1
        : 0;
    final graphRows = (remaining - reserve).clamp(0, 14);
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
    if (row >= bottom - 2) return;
    if (roomy && bottom - row > 6) row++;
    dividers.add(row++);
    if (roomy && bottom - row > 5) row++;
    if (row >= bottom) return;
    if (remote) {
      if (row + 2 < bottom) {
        body[row++] = pair(
          paint('Remote console', strong),
          paint('  $panelName', theme.muted),
          width,
        );
        if (roomy && row + 1 < bottom) row++;
      }
      body[row] = paint(
        snapshot.operationBlockReasonFor(id) != null
            ? 'Console unavailable'
            : 'Open Console to see live output.',
        theme.muted,
      );
      return;
    }
    backgrounds[row] = theme.alternateRow;
    body[row++] = pair(
      paint('Console', strong),
      paint('latest.log', theme.muted),
      width,
    );
    final tail = logs ?? const <String>[];
    final end =
        tail.lastIndexWhere((s) => s.trim().isNotEmpty && s.trim() != '>') + 1;
    final logRows = bottom - row;
    if (logRows <= 0) return;
    for (int i = 0; i < logRows; i++) {
      backgrounds[row + i] = i < end && i.isOdd
          ? theme.alternateRow
          : theme.panel;
    }
    if (end == 0) {
      body[row] = paint('Waiting for console output', theme.faint);
    }
    for (int i = (end - logRows).clamp(0, end); i < end; i++) {
      final line = monitorPlainText(tail[i]);
      final split = line.startsWith('[') ? line.indexOf(']') : -1;
      body[row++] = split > 0 && split <= 12
          ? paint(line.substring(0, split + 1), theme.muted) +
                paint(line.substring(split + 1), theme.text)
          : paint(line, theme.text);
    }
  }

  void _actions() {
    final instance = selected;
    final available = checked.isNotEmpty
        ? _bulkButtons(snapshot, checked)
        : remote && instance == null
        ? (snapshot.unavailable
              ? _remoteEmptyWorkspaceButtons
              : _remoteWorkspaceButtons)
        : instance == null
        ? const [newInstanceButton]
        : _selectionButtons(
            snapshot.latestFor(instance),
            busy: snapshot.pending.containsKey(instance),
            operationBlockReason: snapshot.operationBlockReasonFor(instance),
            remote: remote,
            groupedLocal: !remote,
          );
    final enter = glyphs.isAscii ? 'Enter' : '↵';
    final controls = checked.isNotEmpty || instance == null
        ? available
        : [
            for (final id in [
              actConsoleHitId,
              if (snapshot.pending.containsKey(instance)) actDetailHitId,
              if (!snapshot.pending.containsKey(instance)) actMoreHitId,
              actStopHitId,
            ])
              ...available.where((button) => button.id == id),
          ];
    final gap = width >= 70 ? 3 : 1;
    final count = controls.length;
    final slotsWidth = (width - (count - 1) * gap).clamp(1, 28 * count);
    int x = (width - slotsWidth - (count - 1) * gap) ~/ 2;
    for (int i = 0; i < count; i++) {
      final button = controls[i];
      final id = button.id;
      final (key, text) = switch (id) {
        actConsoleHitId => ('O', 'Console'),
        actMoreHitId => (enter, 'Actions'),
        actDetailHitId => ('d', 'Details'),
        actStopHitId => ('S', 'Stop'),
        wsMoreHitId => ('w', 'Workspace'),
        wsNewHitId => ('+', 'New server'),
        wsConnectHitId => ('c', 'Connection'),
        clearSelectionHitId => ('x', 'Clear'),
        _ => (instance == null && checked.isEmpty ? enter : '', button.label),
      };
      final slot = slotsWidth ~/ count + (i < slotsWidth % count ? 1 : 0);
      final primary = i == 0 && button.enabled && checked.isEmpty;
      final rows = renderActionButton(
        button: button,
        key: key,
        text: text,
        width: slot,
        theme: theme,
        primary: primary,
        active: hot(id),
      );
      for (int j = 0; j < rows.length; j++) {
        final y = actionTop + j;
        final cell = rows[j];
        body[y] = Ansi.padVisible(body[y], x) + cell;
        if (button.enabled) hit(id, y, inset + x, slot);
      }
      x += slot + gap;
    }
  }

  String _footer(DateTime clock) {
    final room = columns - 2 * inset;
    final time =
        '${clock.hour.toString().padLeft(2, '0')}:${clock.minute.toString().padLeft(2, '0')}';
    final spacer = columns >= 120
        ? '   '
        : columns < 66
        ? ' '
        : '  ';
    final items = [
      if (idle)
        if (snapshot.pending.containsKey(selected))
          ('d', 'Details', actDetailHitId)
        else
          (glyphs.isAscii ? 'Enter' : '↵', 'Actions', actMoreHitId),
      if (checked.isNotEmpty) ('${checked.length}', 'selected', ''),
      if (remote)
        ('c', columns < 66 ? 'Connect' : 'Connection', wsConnectHitId)
      else
        ('p', 'Projects', wsProjectsHitId),
      (
        'Ctrl+K',
        columns < 62 && (idle || checked.isNotEmpty) ? 'Menu' : 'Commands',
        commandsHitId,
      ),
      ('?', 'Keys', shortcutsHitId),
      ('q', 'Quit', ''),
    ];
    String out = '';
    for (final (key, name, id) in items) {
      final x = Ansi.visibleLength(out);
      final text =
          paint(key, id.isNotEmpty && hot(id) ? theme.accent : strong) +
          paint(' $name', theme.muted);
      final n = Ansi.visibleLength(text);
      if (x + n > room) continue;
      if (id.isNotEmpty) hit(id, lines - 1, inset + x, n);
      out += text + spacer;
    }
    return Ansi.visibleLength(out) + 5 <= room
        ? pair(out, paint(time, theme.muted), room)
        : fit(out, room);
  }
}
