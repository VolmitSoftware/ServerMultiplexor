/// A row of tabs: one active, each with its key and an optional count.
library;

import 'ansi.dart';
import 'button.dart';
import 'theme.dart';

class TabSpec {
  const TabSpec({
    required this.id,
    required this.label,
    this.key = '',
    this.badge = '',
    this.tone,
  });

  final String id;
  final String label;
  final String key;

  /// A count or state after the label.
  final String badge;

  /// The escape [badge] is painted in, muted when null.
  final String? tone;
}

class TabBarRender {
  const TabBarRender({
    required this.rows,
    required this.spans,
    required this.width,
  });

  final List<String> rows;
  final List<ButtonSpan> spans;
  final int width;
}

/// The id [step] tabs away from [active], wrapping at both ends.
String stepTab(List<TabSpec> tabs, String active, int step) {
  final int index = tabs.indexWhere((TabSpec tab) => tab.id == active);
  return tabs[(index + step) % tabs.length].id;
}

/// Lays [tabs] out in at most [width] columns. The active tab is a filled
/// block, or bracketed in a theme without fills. [tall] adds a row above and
/// an underline below, [focused] fills the active tab with the primary
/// colour. Short of room, the badges go first, then the keys, then the tabs
/// furthest from the active one.
TabBarRender renderTabBar({
  required List<TabSpec> tabs,
  required String activeId,
  required int width,
  required MonitorTheme theme,
  String? hotId,
  bool tall = false,
  bool focused = false,
}) {
  int size(TabSpec tab, bool keys, bool badges) =>
      2 +
      Ansi.visibleLength(tab.label) +
      (keys && tab.key.isNotEmpty ? Ansi.visibleLength(tab.key) + 1 : 0) +
      (badges && tab.badge.isNotEmpty ? Ansi.visibleLength(tab.badge) + 1 : 0);
  int total(List<TabSpec> shown, bool keys, bool badges) => shown.fold(
    shown.length - 1,
    (int sum, TabSpec tab) => sum + size(tab, keys, badges),
  );

  final bool badges = total(tabs, true, true) <= width;
  final bool keys = badges || total(tabs, true, false) <= width;
  final List<TabSpec> shown = List<TabSpec>.of(tabs);
  while (shown.length > 1 && total(shown, keys, badges) > width) {
    final int active = shown.indexWhere((TabSpec tab) => tab.id == activeId);
    shown.removeAt(active > shown.length - 1 - active ? 0 : shown.length - 1);
  }

  final bool filled = theme.alternateRow.isNotEmpty;
  final StringBuffer top = StringBuffer();
  final StringBuffer row = StringBuffer();
  final StringBuffer rule = StringBuffer();
  final List<ButtonSpan> spans = <ButtonSpan>[];
  int x = 0;
  for (final TabSpec tab in shown) {
    if (x > 0) {
      top.write(' ');
      row.write(' ');
      rule.write(theme.paint(theme.glyphs.frameH, theme.divider));
      x++;
    }
    final bool active = tab.id == activeId;
    final bool hot = tab.id == hotId;
    final int columns = size(tab, keys, badges).clamp(0, width - x);
    final bool lit = active && focused && filled;
    final String background = lit
        ? theme.primaryButton
        : active
        ? theme.selectionBar
        : hot
        ? theme.alternateRow
        : '';
    final String ink = lit
        ? '${theme.bold}${theme.primaryButton}'
        : active
        ? '${theme.bold}${theme.textStrong}'
        : hot
        ? theme.accent
        : theme.muted;
    final bool bracketed = active && !filled;
    final StringBuffer cell = StringBuffer(
      theme.paint(bracketed ? '[' : ' ', ink),
    );
    if (keys && tab.key.isNotEmpty) {
      cell.write(
        theme.paint('${tab.key} ', active && !lit ? theme.accent : ink),
      );
    }
    cell.write(theme.paint(tab.label, ink));
    if (badges && tab.badge.isNotEmpty) {
      cell.write(
        theme.paint(' ${tab.badge}', lit ? ink : tab.tone ?? theme.muted),
      );
    }
    cell.write(theme.paint(bracketed ? ']' : ' ', ink));
    String fill(String text) =>
        background.isEmpty ? text : theme.surface(text, background);
    top.write(fill(' ' * columns));
    row.write(fill(Ansi.clipVisible(cell.toString(), columns)));
    rule.write(
      theme.paint(
        theme.glyphs.frameH * columns,
        active ? theme.accent : theme.divider,
      ),
    );
    spans.add(ButtonSpan(id: tab.id, colStart: x, colEnd: x + columns));
    x += columns;
  }
  return TabBarRender(
    rows: <String>[
      if (tall) top.toString(),
      row.toString(),
      if (tall) rule.toString(),
    ],
    spans: spans,
    width: x,
  );
}
