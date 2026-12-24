import 'dart:math' as math;

import 'ansi.dart';
import 'button.dart';
import 'modal_surface.dart';
import 'panel.dart';
import 'tab_bar.dart';
import 'term_events.dart';
import 'theme.dart';

class PaletteEntry {
  const PaletteEntry(this.id, this.label, [this.key = '', this.group = '']);

  final String id;
  final String label;
  final String key;

  /// The tab the entry is found under, besides the one with everything.
  final String group;
}

typedef PaletteLine = ({String text, bool failed});

/// An in-place list. Only the host dispatches actions, after rechecking its
/// selection. Reference and error cards never execute their rows.
class CommandPalette {
  CommandPalette(
    this.entries, {
    this.title = 'Commands',
    this.reference = false,
  });

  /// A card of wrapped text, scrolled by line.
  CommandPalette.text({required this.title, required List<PaletteLine> lines})
    : entries = const <PaletteEntry>[],
      reference = true,
      _lines = lines;

  static const String runHitId = 'palette:run';
  static const String backHitId = 'palette:back';
  static const String _tabPrefix = 'palette:tab:';

  final List<PaletteEntry> entries;
  final String title;
  final bool reference;
  List<PaletteLine>? _lines;
  late final List<String> _groups = <String>[
    'All',
    ...<String>{
      for (final PaletteEntry entry in entries)
        if (entry.group.isNotEmpty) entry.group,
    },
  ];
  int _group = 0;
  String _query = '';
  bool closed = false;
  int _index = 0, _capacity = 1, _top = 0, _left = 0, _height = 0, _width = 0;
  int _first = 0;
  String? _pressed, _hovered;
  List<PaletteEntry> _rows = <PaletteEntry>[];
  final Map<int, int> _visible = <int, int>{};
  int _tabRow = -1;
  List<ButtonSpan> _tabs = const <ButtonSpan>[];
  List<ButtonSpan> _chips = const <ButtonSpan>[];

  /// What the pointer has lit, to redraw only when that changes.
  (int, String?) get pointed => (_index, _hovered);

  void _wrap(List<PaletteLine> lines, int width) {
    _rows = <PaletteEntry>[];
    for (final (:String text, :bool failed) in lines) {
      String rest = text;
      while (rest.isNotEmpty) {
        final String indent = rest.length == text.length ? '' : '  ';
        String line = Ansi.clipVisible(rest, width - indent.length);
        if (line.isEmpty) break;
        final int space = line.lastIndexOf(' ');
        if (line.length < rest.length && space > line.length ~/ 2) {
          line = line.substring(0, space);
        }
        _rows.add(PaletteEntry(failed ? 'failed' : '', indent + line));
        rest = rest.substring(line.length).trimLeft();
      }
    }
  }

  static Iterable<String> _words(String text) => text
      .toLowerCase()
      .split(RegExp(r'[\s/·-]+'))
      .where((String word) => word.isNotEmpty);

  void _match() {
    final List<String> terms = _words(_query).toList();
    _rows = entries.where((PaletteEntry item) {
      if (_group > 0 && item.group != _groups[_group]) return false;
      // A search for Start must never select Restart on a live server.
      final List<String> words = _words('${item.label} ${item.key}').toList();
      return terms.every(
        (String term) => words.any((String word) => word.startsWith(term)),
      );
    }).toList();
  }

  void _move(int delta) {
    _index = (_index + delta).clamp(0, math.max(0, _rows.length - 1));
  }

  void _show(int group) {
    _group = group % _groups.length;
    _index = _first = 0;
  }

  String? _accept() {
    if (reference) return null;
    // Keys can arrive faster than frames.
    _match();
    _move(0);
    if (_rows.isEmpty) return null;
    closed = true;
    return _rows[_index].id;
  }

  /// The row, tab or chip under [event], null for the card itself.
  String? _at(int x, int y) {
    final List<ButtonSpan> spans = y == _tabRow
        ? _tabs
        : y == _top + _height - 1
        ? _chips
        : const <ButtonSpan>[];
    for (final ButtonSpan span in spans) {
      if (x >= span.colStart && x < span.colEnd) return span.id;
    }
    final int? row = _visible[y];
    return row == null ? null : '$row';
  }

  String? handle(TermEvent event) {
    final int x = event.col - 1, y = event.row - 1;
    final bool inside =
        x >= _left && x < _left + _width && y >= _top && y < _top + _height;
    final String? hit = inside ? _at(x, y) : null;
    final int? row = hit == null ? null : int.tryParse(hit);
    switch (event.kind) {
      case TermEventKind.escape:
      case TermEventKind.ctrlC:
      case TermEventKind.ctrlK:
        closed = true;
      case TermEventKind.enter:
        return _accept();
      case TermEventKind.tab:
        _show(_group + (event.shift ? -1 : 1));
      case TermEventKind.arrowUp:
      case TermEventKind.wheelUp:
        _move(-1);
      case TermEventKind.arrowDown:
      case TermEventKind.wheelDown:
        _move(1);
      case TermEventKind.home:
        _index = 0;
      case TermEventKind.end:
        _move(_rows.length);
      case TermEventKind.pageDown:
        _move(_capacity);
      case TermEventKind.pageUp:
        _move(-_capacity);
      case TermEventKind.mouseDown:
        if (event.button != 0) break;
        if (!inside) closed = true;
        _pressed = hit;
        if (row != null && _lines == null) _index = row;
      case TermEventKind.mouseUp:
        final String? pressed = _pressed;
        _pressed = null;
        if (event.button != 0 || hit == null || hit != pressed) break;
        if (hit.startsWith(_tabPrefix)) {
          _show(int.parse(hit.substring(_tabPrefix.length)));
        } else if (hit == backHitId) {
          closed = true;
        } else if (hit == runHitId) {
          return _accept();
        } else if (!reference && row != null) {
          _index = row;
          return _accept();
        }
      case TermEventKind.mouseMove:
        _hovered = row == null ? hit : null;
        if (row != null && !reference) _index = row;
      case TermEventKind.backspace:
        if (_query.isNotEmpty) {
          _query = String.fromCharCodes(_query.runes.toList()..removeLast());
          _index = 0;
        }
      case TermEventKind.char:
        if (reference && event.char == '?') {
          closed = true;
        } else if (_lines == null && _query.length < 128) {
          _query += event.char;
          _index = 0;
        }
      default:
        break;
    }
    return null;
  }

  List<String> render(
    List<String> base,
    int columns,
    int lines,
    MonitorTheme theme,
  ) {
    _visible.clear();
    _tabRow = -1;
    if (columns < 16 || lines < 4) {
      _rows = <PaletteEntry>[];
      _pressed = null;
      _chips = const <ButtonSpan>[];
      return List<String>.generate(
        lines,
        (int i) => Ansi.padVisible(
          Ansi.clipVisible(i == 0 ? 'Esc back' : '', columns),
          columns,
        ),
      );
    }
    _width = math.min(64, columns - (columns >= 36 ? 4 : 0));
    _left = (columns - _width) ~/ 2;
    final int inner = _width - 4;
    final bool search = _lines == null && lines >= 6;
    final bool tabbed = _groups.length > 2 && lines >= 12;
    if (!tabbed) _group = 0;
    final List<PaletteLine>? text = _lines;
    text == null ? _match() : _wrap(text, inner);
    _move(0);
    final int inset = (tabbed ? 2 : 0) + (search ? 2 : 0);
    _capacity = math.max(1, math.min(12, lines - 4 - inset));
    // Keep mouse targets stationary as the pointer crosses visible rows.
    if (_lines != null || _index < _first) _first = _index;
    if (_index >= _first + _capacity) _first = _index - _capacity + 1;
    _first = _first.clamp(0, math.max(0, _rows.length - _capacity)).toInt();
    if (_lines != null) _index = _first;
    final int start = _first;
    // The height stays put while a search narrows the rows.
    final int count = math.min<int>(
      _capacity,
      _lines == null ? entries.length : _rows.length,
    );
    _height = 2 + inset + math.max(count, 1);
    _top = (lines - _height) ~/ 2;
    final List<String> content = <String>[];
    if (tabbed) {
      final TabBarRender bar = renderTabBar(
        tabs: <TabSpec>[
          for (final (int index, String group) in _groups.indexed)
            TabSpec(id: '$_tabPrefix$index', label: group),
        ],
        activeId: '$_tabPrefix$_group',
        width: inner,
        theme: theme,
        hotId: _hovered,
      );
      _tabRow = _top + 1;
      _tabs = shiftSpans(bar.spans, _left + 2);
      content
        ..addAll(bar.rows)
        ..add('');
    }
    if (search) {
      final String cursor = theme.glyphs.isAscii ? '_' : '▏';
      final String field = _query.isEmpty
          ? theme.paint(
              reference ? 'Filter shortcuts' : 'Type a command',
              theme.muted,
            )
          : theme.paint(
              Ansi.skipPlainColumns(
                    _query,
                    math.max(0, Ansi.visibleLength(_query) - inner + 4),
                  ) +
                  cursor,
              theme.textStrong,
            );
      content
        ..add(theme.paint('> ', theme.accent) + field)
        ..add(theme.paint(theme.glyphs.frameH * inner, theme.divider));
    }
    if (_rows.isEmpty && count == 0) {
      content.add(theme.paint('No matches', theme.muted));
    }
    for (int i = start; i < start + count; i++) {
      if (i >= _rows.length) {
        content.add(i == 0 ? theme.paint('No matches', theme.muted) : '');
        continue;
      }
      final PaletteEntry entry = _rows[i];
      final bool active = i == _index && _lines == null;
      final String marker = _lines != null
          ? ''
          : active
          ? '${theme.glyphs.selector} '
          : '  ';
      final String key = entry.key.isEmpty ? '' : '  ${entry.key}';
      final int room = math.max(0, inner - marker.length - key.length);
      final String label = Ansi.padVisible(
        Ansi.ellipsize(entry.label, room, theme.glyphs.ellipsis),
        room,
      );
      _visible[_top + 1 + content.length] = i;
      content.add(
        theme.surface(
          theme.paint(marker, theme.accent) +
              theme.paint(
                label,
                active
                    ? '${theme.bold}${theme.textStrong}'
                    : reference && entry.id == 'failed'
                    ? theme.danger
                    : theme.text,
              ) +
              theme.paint(key, active ? theme.accent : theme.muted),
          active ? theme.selectionBar : theme.panel,
        ),
      );
    }
    final CardRender card = renderCard(
      title: title,
      badge: _rows.length > _capacity
          ? '${start + 1}–${start + _capacity} / ${_rows.length}'
          : null,
      content: content,
      buttons: <ButtonSpec>[
        if (!reference)
          const ButtonSpec(id: runHitId, label: 'Run', shortcut: 'Enter'),
        const ButtonSpec(id: backHitId, label: 'Back', shortcut: 'Esc'),
      ],
      width: _width,
      theme: theme,
      hoveredId: _hovered,
      pressedId: _pressed,
    );
    _chips = shiftSpans(card.spans, _left);
    return modalSurface(
      base: base,
      card: card.rows,
      columns: columns,
      lines: lines,
      theme: theme,
    );
  }
}
