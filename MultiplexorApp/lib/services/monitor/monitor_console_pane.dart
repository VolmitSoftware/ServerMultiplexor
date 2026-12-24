/// Draws a server's console: tabs, the lines a [ConsoleView] shows and a
/// scroll bar. Pure apart from laying the view out.
library;

import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/button.dart';
import '../../utils/terminal/tab_bar.dart';
import '../../utils/terminal/term_events.dart';
import '../../utils/terminal/theme.dart';
import 'console_log.dart';
import 'console_text.dart';
import 'console_view.dart';
import 'monitor_hitbox.dart';

/// One server's console and how it is being used.
final class ConsolePane {
  const ConsolePane({
    required this.view,
    this.focused = false,
    this.zoomed = false,
    this.wrap = true,
    this.message,
  });

  final ConsoleView view;

  /// Typing goes to this console.
  final bool focused;
  final bool zoomed;
  final bool wrap;

  /// Why there is nothing to show, such as a remote console connecting.
  final String? message;
}

/// Rows of exactly the requested size with the background each one sits on.
final class ConsolePaneRender {
  const ConsolePaneRender(this.rows, this.backgrounds, this.hitboxes);

  final List<String> rows;
  final List<String> backgrounds;
  final List<MonitorHitbox> hitboxes;
}

KeyHint zoomHint(ConsolePane pane) =>
    ('Ctrl+O', pane.zoomed ? 'Smaller' : 'Full size', consoleZoomHitId);

/// What the keys do while [pane] takes the typing, after the one that leaves.
List<KeyHint> consoleHints(ConsolePane pane, MonitorGlyphs glyphs) {
  final List<ConsoleTab> tabs = pane.view.tabs;
  final ConsoleTab next = tabs[(tabs.indexOf(pane.view.tab) + 1) % tabs.length];
  return <KeyHint>[
    (glyphs.isAscii ? 'Up' : '↑', 'History', keyHitId(TermEventKind.arrowUp)),
    ('PgUp', 'Scroll', keyHitId(TermEventKind.pageUp)),
    ('Tab', next.label, keyHitId(TermEventKind.tab)),
    ('Ctrl+F', 'Find', consoleFindHitId),
    zoomHint(pane),
    ('/', 'Commands', promptHitId),
  ];
}

String _countBadge(({int lines, bool more})? count) => switch (count) {
  null => '',
  (lines: 0, more: _) => '',
  (lines: final int lines, more: final bool more) =>
    lines > 999 ? '999+' : '$lines${more ? '+' : ''}',
};

/// Draws [pane]. The region under the pointer is [hot], the chip whose menu
/// is open is [lit].
ConsolePaneRender renderConsolePane({
  required ConsolePane pane,
  required int width,
  required int height,
  required int top,
  required int left,
  required MonitorTheme theme,
  String? hot,
  String? lit,
}) {
  final ConsoleView view = pane.view;
  final MonitorGlyphs glyphs = theme.glyphs;
  final List<MonitorHitbox> hits = <MonitorHitbox>[];
  void hit(
    String id,
    int row,
    int column,
    int size, {
    int rows = 1,
    MonitorHitKind kind = MonitorHitKind.button,
  }) => hits.add(
    MonitorHitbox(
      id: id,
      row: top + row + rows ~/ 2,
      height: rows,
      colStart: left + column,
      colEnd: left + column + size,
      kind: kind,
    ),
  );

  final int bodyRows = height - 1;
  final int room = width - 2;
  final ConsolePage page = view.layout(
    width: room,
    height: bodyRows < 1 ? 1 : bodyRows,
    wrap: pane.wrap,
    theme: theme,
  );

  // Heading: tabs on the left, where the view stands on the right.
  final (String, String) found = view.query.isEmpty
      ? ('', '')
      : view.searching
      ? ('Searching${glyphs.ellipsis}', theme.muted)
      : view.matches.isEmpty
      ? ('No match', theme.warn)
      : ('${view.matchNumber}/${view.matches.length}', theme.accent);
  final String status = theme.paint(found.$1, found.$2);
  final List<ButtonSpec> chips = <ButtonSpec>[
    if (!page.following)
      ButtonSpec(
        id: consoleEndHitId,
        label: page.fresh > 0
            ? '${glyphs.moreBelow} ${page.fresh} new'
            : '${glyphs.moreBelow} End',
      ),
    ButtonSpec(
      id: consoleZoomHitId,
      label: pane.zoomed ? 'Smaller' : 'Full size',
    ),
    const ButtonSpec(id: consoleMenuHitId, label: 'Options', menu: true),
  ];
  // The status and the chips after the tabs, one column between any two.
  int rightWidth() => <int>[
    if (found.$1.isNotEmpty) Ansi.visibleLength(found.$1),
    for (final ButtonSpec chip in chips) chipWidth(chip, theme),
  ].fold(0, (int sum, int part) => sum + 1 + part);
  TabBarRender bar(int room) => renderTabBar(
    tabs: <TabSpec>[
      for (final ConsoleTab tab in view.tabs)
        TabSpec(
          id: '$consoleTabHitPrefix${tab.name}',
          label: tab.label,
          badge: _countBadge(view.countOf(tab)),
          tone: tab == ConsoleTab.errors ? theme.danger : theme.warn,
        ),
    ],
    activeId: '$consoleTabHitPrefix${view.tab.name}',
    width: room < 1 ? 1 : room,
    theme: theme,
    hotId: hot,
    focused: pane.focused,
  );
  final int wanted = bar(width).width;
  while (chips.isNotEmpty && wanted + rightWidth() > width) {
    // The way back to the newest line stays longest.
    if (chips.length == 1 && !page.following) break;
    chips.removeLast();
  }
  final TabBarRender tabs = bar(width - rightWidth());
  for (final ButtonSpan span in tabs.spans) {
    hit(span.id, 0, span.colStart, span.colEnd - span.colStart);
  }
  final ButtonRowRender buttons = layoutChips(
    buttons: chips,
    width: width,
    theme: theme,
    hoveredId: hot,
    pressedId: lit,
  );
  final int chipsStart = width - Ansi.visibleLength(buttons.row);
  for (final ButtonSpan span in buttons.spans) {
    hit(span.id, 0, chipsStart + span.colStart, span.colEnd - span.colStart);
  }
  final int statusStart = width - rightWidth() + 1;
  final List<String> rows = <String>[
    Ansi.padVisible(
          Ansi.padVisible(tabs.rows.single, statusStart) + status,
          chipsStart,
        ) +
        buttons.row,
  ];
  final List<String> backgrounds = <String>[theme.canvas];
  if (bodyRows < 1) return ConsolePaneRender(rows, backgrounds, hits);

  hit(
    consoleBodyHitId,
    1,
    0,
    room,
    rows: bodyRows,
    kind: MonitorHitKind.console,
  );
  if (page.scrolls) {
    hit(
      consoleBarHitId,
      1,
      room,
      2,
      rows: bodyRows,
      kind: MonitorHitKind.console,
    );
  }
  final int thumb = page.scrolls
      ? ((page.end - page.start) * bodyRows).round().clamp(1, bodyRows)
      : 0;
  // The thumb only touches an end when the view is really there.
  int thumbTop = page.following
      ? bodyRows - thumb
      : (page.start * bodyRows).floor().clamp(0, bodyRows - thumb);
  if (!page.following && thumbTop == bodyRows - thumb && thumbTop > 1) {
    thumbTop--;
  }
  final String empty =
      pane.message ??
      switch (view.tab) {
        _ when !view.source.available => 'No output yet',
        ConsoleTab.warnings => 'No warnings',
        ConsoleTab.errors => 'No errors',
        _ => 'No output yet',
      };
  for (int row = 0; row < bodyRows; row++) {
    final ConsoleRow? content = row < page.rows.length ? page.rows[row] : null;
    String text = content?.text ?? '';
    String background = theme.listRow;
    if (content == null) {
      if (page.rows.isEmpty && row == 0) text = theme.paint(empty, theme.muted);
    } else {
      final ConsoleLine line = content.line;
      final bool current = line.id == view.match;
      if (view.selected(line) || current) {
        background = theme.selectionBar;
      } else if (line.id.isOdd) {
        background = theme.listRowAlternate;
      }
      if (theme.depth == ColorDepth.none) {
        text = Ansi.strip(text);
      } else if (view.query.isNotEmpty) {
        text = highlightConsoleText(
          text,
          view.query,
          on: '\x1b[7m',
          off: '\x1b[27m',
        );
      }
    }
    String bar = '  ';
    if (page.scrolls) {
      final bool on = row >= thumbTop && row < thumbTop + thumb;
      bar =
          ' ${theme.paint(on ? (glyphs.isAscii ? '#' : '┃') : glyphs.frameV, on ? (hot == consoleBarHitId || pane.focused ? theme.accent : theme.muted) : theme.divider)}';
    }
    rows.add(Ansi.padVisible(Ansi.clipVisible(text, room), room) + bar);
    backgrounds.add(background);
  }
  return ConsolePaneRender(rows, backgrounds, hits);
}
