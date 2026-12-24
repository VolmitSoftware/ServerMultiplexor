import 'dart:math' as math;

import 'ansi.dart';
import 'modal_surface.dart';
import 'panel.dart';
import 'term_events.dart';
import 'theme.dart';

/// One row of a [PopupMenu]: an action, a parent with [children], or a
/// separator with an optional heading.
class PopupItem {
  const PopupItem({
    required this.id,
    required this.label,
    this.key = '',
    this.value = '',
    this.danger = false,
    this.enabled = true,
    this.checked,
    this.children = const <PopupItem>[],
  }) : separator = false;

  const PopupItem.separator([this.label = ''])
    : id = '',
      key = '',
      value = '',
      danger = false,
      enabled = false,
      checked = null,
      children = const <PopupItem>[],
      separator = true;

  final String id;
  final String label;
  final String key;

  /// The current setting, or why the row is disabled.
  final String value;
  final bool danger;
  final bool enabled;

  /// Whether this choice or toggle is on, null for a plain action.
  final bool? checked;
  final List<PopupItem> children;
  final bool separator;
}

/// The cells of the control a menu opens from, rows and columns half open.
/// A context menu passes the one cell under the pointer.
typedef PopupAnchor = ({int top, int bottom, int start, int end});

class _Level {
  _Level(this.items, this.title, String? selectedId) {
    index = items.indexWhere(
      (PopupItem item) => item.enabled && item.id == selectedId,
    );
    if (index < 0) {
      index = items.indexWhere(
        (PopupItem item) => item.enabled && item.checked == true,
      );
    }
    if (index < 0) index = items.indexWhere((PopupItem item) => item.enabled);
  }

  final List<PopupItem> items;
  final String title;
  int index = -1;
  int first = 0;
  int capacity = 1;
  int left = 0, top = 0, width = 0, height = 0;

  PopupItem? get selected => index < 0 ? null : items[index];

  void step(int delta) {
    if (index < 0) return;
    do {
      index = (index + delta) % items.length;
    } while (!items[index].enabled);
  }

  void jump(int target, int direction) {
    if (index < 0) return;
    int next = target.clamp(0, items.length - 1);
    while (next >= 0 && next < items.length && !items[next].enabled) {
      next += direction;
    }
    if (next >= 0 && next < items.length) index = next;
  }

  bool contains(int x, int y) =>
      x >= left && x < left + width && y >= top && y < top + height;

  int? rowAt(int x, int y) {
    if (!contains(x, y) || y == top || y == top + height - 1) return null;
    final int row = first + y - top - 1;
    return row < items.length ? row : null;
  }
}

/// A menu that drops from a button or opens at the pointer, over a screen
/// that stays as it was. Submenus open beside their row.
class PopupMenu {
  PopupMenu({
    required String title,
    required List<PopupItem> items,
    required this.anchor,
    String? selectedId,
  }) : _levels = <_Level>[_Level(items, title, selectedId)];

  final PopupAnchor anchor;
  final List<_Level> _levels;
  (int, int)? _pressed;
  bool closed = false;

  String? get selectedId => _levels.last.selected?.id;

  /// Open submenus.
  int get depth => _levels.length - 1;

  /// Whether the selected row opens a submenu.
  bool get selectedOpens => _levels.last.selected?.children.isNotEmpty ?? false;

  /// Whether the pointer of [event] is on the menu.
  bool covers(TermEvent event) =>
      _levelAt(event.col - 1, event.row - 1) != null;

  /// Feeds one event in; returns the id of the row it ran, if any.
  String? handle(TermEvent event) {
    final _Level level = _levels.last;
    switch (event.kind) {
      case TermEventKind.ctrlC:
        closed = true;
      case TermEventKind.escape:
        _back(close: true);
      case TermEventKind.arrowLeft:
        _back(close: false);
      case TermEventKind.arrowRight:
        if (level.selected?.children.isNotEmpty == true) return _run(level);
      case TermEventKind.enter:
        return _run(level);
      case TermEventKind.arrowUp || TermEventKind.wheelUp:
        level.step(-1);
      case TermEventKind.arrowDown || TermEventKind.wheelDown:
        level.step(1);
      case TermEventKind.tab:
        level.step(event.shift ? -1 : 1);
      case TermEventKind.home:
        level.jump(0, 1);
      case TermEventKind.end:
        level.jump(level.items.length - 1, -1);
      case TermEventKind.pageUp:
        level.jump(level.index - level.capacity, 1);
      case TermEventKind.pageDown:
        level.jump(level.index + level.capacity, -1);
      case TermEventKind.char:
        return _type(event.char);
      case TermEventKind.delete:
        return _type('Del');
      case TermEventKind.mouseMove:
        _point(event.col - 1, event.row - 1);
      case TermEventKind.mouseDown:
        final (int, int)? row = _point(event.col - 1, event.row - 1);
        _pressed = row;
        if (row == null && _levelAt(event.col - 1, event.row - 1) == null) {
          closed = true;
        }
      case TermEventKind.mouseUp:
        final (int, int)? pressed = _pressed;
        _pressed = null;
        if (pressed != null &&
            pressed == _point(event.col - 1, event.row - 1)) {
          return _run(_levels[pressed.$1]);
        }
      default:
        break;
    }
    return null;
  }

  void _back({required bool close}) {
    if (_levels.length > 1) {
      _levels.removeLast();
    } else if (close) {
      closed = true;
    }
  }

  String? _run(_Level level) {
    final PopupItem? item = level.selected;
    if (item == null) return null;
    _levels.length = _levels.indexOf(level) + 1;
    if (item.children.isNotEmpty) {
      _levels.add(_Level(item.children, item.label, null));
      return null;
    }
    closed = true;
    return item.id;
  }

  String? _type(String char) {
    if (char == ' ') return _run(_levels.last);
    final List<PopupItem> items = _levels.last.items;
    final PopupItem? item =
        _find(items, (PopupItem i) => i.key == char) ??
        _find(
          items,
          (PopupItem i) => i.key.toLowerCase() == char.toLowerCase(),
        );
    if (item == null || !item.enabled) return null;
    closed = true;
    return item.id;
  }

  /// The row a shortcut names: on this level first, then inside submenus.
  static PopupItem? _find(
    List<PopupItem> items,
    bool Function(PopupItem) test,
  ) {
    for (final PopupItem item in items) {
      if (!item.separator && item.children.isEmpty && test(item)) return item;
    }
    for (final PopupItem item in items) {
      final PopupItem? nested = _find(item.children, test);
      if (nested != null) return nested;
    }
    return null;
  }

  int? _levelAt(int x, int y) {
    for (int i = _levels.length - 1; i >= 0; i--) {
      if (_levels[i].contains(x, y)) return i;
    }
    return null;
  }

  /// Highlights the row under the pointer and names it, if it can run.
  (int, int)? _point(int x, int y) {
    final int? depth = _levelAt(x, y);
    if (depth == null) return null;
    final _Level level = _levels[depth];
    final int? row = level.rowAt(x, y);
    if (row == null || !level.items[row].enabled) return null;
    if (depth < _levels.length - 1 && row != level.index) {
      _levels.length = depth + 1;
    }
    level.index = row;
    return (depth, row);
  }

  List<String> render(
    List<String> base,
    int columns,
    int lines,
    MonitorTheme theme,
  ) {
    List<String> rows = <String>[
      for (int y = 0; y < lines; y++)
        Ansi.padVisible(
          Ansi.clipVisible(y < base.length ? base[y] : '', columns),
          columns,
        ),
    ];
    for (int depth = 0; depth < _levels.length; depth++) {
      final _Level level = _levels[depth];
      final List<String> card = _layout(level, columns, lines, theme);
      if (depth == 0) {
        level.left = anchor.start + level.width <= columns
            ? anchor.start
            : anchor.end >= level.width
            ? anchor.end - level.width
            : columns - level.width;
        level.top = anchor.bottom + level.height <= lines
            ? anchor.bottom
            : anchor.top - level.height;
        if (level.top < 0) level.top = lines - level.height;
      } else {
        final _Level parent = _levels[depth - 1];
        final int right = parent.left + parent.width - 1;
        level.left = right + level.width <= columns
            ? right
            : parent.left + 1 >= level.width
            ? parent.left - level.width + 1
            : columns - level.width;
        level.top = parent.top + parent.index - parent.first;
      }
      level
        ..left = level.left.clamp(0, math.max(0, columns - level.width))
        ..top = level.top.clamp(0, math.max(0, lines - level.height));
      rows = overlaySurface(
        base: rows,
        card: card,
        left: level.left,
        top: level.top,
        columns: columns,
        theme: theme,
      );
    }
    return rows;
  }

  List<String> _layout(
    _Level level,
    int columns,
    int lines,
    MonitorTheme theme,
  ) {
    final MonitorGlyphs glyphs = theme.glyphs;
    final List<PopupItem> items = level.items;
    int widest(int Function(PopupItem) measure) =>
        items.fold(0, (int most, PopupItem i) => math.max(most, measure(i)));
    final int mark = items.any((PopupItem i) => i.checked != null) ? 2 : 0;
    final int keys = widest((PopupItem i) => Ansi.visibleLength(i.key));
    final int tail =
        (keys == 0 ? 0 : keys + 3) +
        (items.any((PopupItem i) => i.children.isNotEmpty) ? 2 : 0);
    final int body = widest(
      (PopupItem i) =>
          Ansi.visibleLength(i.label) +
          (i.value.isEmpty ? 0 : 3 + Ansi.visibleLength(i.value)),
    );
    level.width = math.min(
      columns,
      math.max(mark + body + tail + 4, Ansi.visibleLength(level.title) + 6),
    );
    level.capacity = math.min(items.length, math.max(1, lines - 2));
    if (level.index >= 0) {
      if (level.index < level.first) level.first = level.index;
      if (level.index >= level.first + level.capacity) {
        level.first = level.index - level.capacity + 1;
      }
    }
    level.first = level.first.clamp(0, items.length - level.capacity);
    final int inner = math.max(0, level.width - 4);

    String line(int index) {
      final PopupItem item = items[index];
      if (item.separator) {
        final String heading = item.label.isEmpty ? '' : '${item.label} ';
        return theme.paint(heading, theme.muted) +
            theme.paint(
              glyphs.frameH * math.max(0, inner - Ansi.visibleLength(heading)),
              theme.divider,
            );
      }
      final bool active = index == level.index;
      final String ink = !item.enabled
          ? theme.faint
          : item.danger
          ? theme.danger
          : active
          ? theme.textStrong
          : theme.text;
      final String key = Ansi.padVisible(item.key, keys);
      final String right =
          theme.paint(item.value, item.enabled ? theme.muted : theme.faint) +
          (keys == 0
              ? ''
              : '   ${theme.paint(key, item.enabled ? theme.accent : theme.faint)}') +
          (tail > (keys == 0 ? 0 : keys + 3)
              ? theme.paint(
                  item.children.isEmpty ? '  ' : ' ${glyphs.selector}',
                  active ? theme.accent : theme.muted,
                )
              : '');
      final String check = mark == 0
          ? ''
          : theme.paint(
              item.checked == true ? '${glyphs.check} ' : '  ',
              '${theme.bold}${theme.accent}',
            );
      final int room = math.max(0, inner - mark - Ansi.visibleLength(right));
      final String text =
          check +
          theme.paint(
            Ansi.padVisible(
              Ansi.ellipsize(item.label, room, glyphs.ellipsis),
              room,
            ),
            active ? '${theme.bold}$ink' : ink,
          ) +
          right;
      return theme.surface(text, active ? theme.selectionBar : theme.panel);
    }

    final bool plain = theme.selectionBar.isEmpty;
    final List<String> card = renderPanel(
      title: level.title,
      content: <String>[
        for (int i = level.first; i < level.first + level.capacity; i++)
          line(i),
      ],
      footer: level.capacity < items.length
          ? '${level.first + 1}-${level.first + level.capacity} / '
                '${items.length}'
          : null,
      width: level.width,
      theme: theme,
      emphasis: PanelEmphasis.active,
    );
    if (plain && level.index >= 0 && level.width > 4) {
      final int y = level.index - level.first + 1;
      card[y] = '${glyphs.selector}${Ansi.skipVisible(card[y], 1)}';
    }
    level.height = card.length;
    return card;
  }
}
