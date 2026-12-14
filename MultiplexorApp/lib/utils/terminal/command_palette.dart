import 'dart:math' as math;

import 'ansi.dart';
import 'modal_surface.dart';
import 'panel.dart';
import 'term_events.dart';
import 'theme.dart';

class PaletteEntry {
  const PaletteEntry(this.id, this.label, [this.key = '']);
  final String id;
  final String label;
  final String key;
}

/// An in-place list. Only the host dispatches actions, after rechecking its
/// selection. Reference and error cards never execute their rows.
class CommandPalette {
  CommandPalette(
    this.entries, {
    this.title = 'Commands',
    this.reference = false,
  });
  CommandPalette.message(String text)
    : entries = const [],
      title = 'Action failed',
      reference = true,
      _message = text;

  final List<PaletteEntry> entries;
  final String title;
  final bool reference;
  String? _message;
  String _query = '';
  bool closed = false;
  int _index = 0, _capacity = 1, _top = 0, _left = 0, _height = 0, _width = 0;
  int? _pressed;
  int _first = 0;
  List<PaletteEntry> _rows = [];
  final _visible = <int, int>{};

  void _filter(int width) {
    final message = _message;
    if (message != null) {
      _rows = [];
      var rest = message;
      while (rest.isNotEmpty) {
        var line = Ansi.clipVisible(rest, width);
        if (line.isEmpty) break;
        final space = line.lastIndexOf(' ');
        if (line.length < rest.length && space > line.length ~/ 2) {
          line = line.substring(0, space);
        }
        _rows.add(PaletteEntry('', line));
        rest = rest.substring(line.length).trimLeft();
      }
    } else {
      final terms = _query.toLowerCase().trim().split(RegExp(r'\s+'));
      _rows = entries.where((item) {
        final text = '${item.label} ${item.key}'.toLowerCase();
        // A search for Start must never select Restart on a live server.
        final words = text.split(RegExp(r'[\s/·-]+'));
        return terms.every(
          (term) => words.any((word) => word.startsWith(term)),
        );
      }).toList();
    }
    _move(0);
  }

  void _move(int delta) {
    _index = (_index + delta).clamp(0, math.max(0, _rows.length - 1));
  }

  String? _accept() {
    if (reference || _rows.isEmpty) return null;
    closed = true;
    return _rows[_index].id;
  }

  String? handle(TermEvent event) {
    final x = event.col - 1, y = event.row - 1;
    final inside =
        x >= _left && x < _left + _width && y >= _top && y < _top + _height;
    final row = inside ? _visible[y] : null;
    switch (event.kind) {
      case TermEventKind.escape:
      case TermEventKind.ctrlC:
      case TermEventKind.ctrlK:
        closed = true;
      case TermEventKind.enter:
        return _accept();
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
        _pressed = row;
        if (row != null && _message == null) _index = row;
      case TermEventKind.mouseUp:
        final pressed = _pressed;
        _pressed = null;
        if (!reference && event.button == 0 && row != null && row == pressed) {
          _index = row;
          return _accept();
        }
      case TermEventKind.mouseMove:
        if (row != null && !reference) _index = row;
      case TermEventKind.backspace:
        if (_query.isNotEmpty) {
          _query = String.fromCharCodes(_query.runes.toList()..removeLast());
          _index = 0;
        }
      case TermEventKind.char:
        if (reference && event.char == '?') {
          closed = true;
        } else if (_message == null && _query.length < 128) {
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
    if (columns < 16 || lines < 4) {
      _rows = [];
      _pressed = null;
      return List.generate(
        lines,
        (i) => Ansi.padVisible(
          Ansi.clipVisible(i == 0 ? 'Esc back' : '', columns),
          columns,
        ),
      );
    }
    _width = math.min(64, columns - (columns >= 36 ? 4 : 0));
    _left = (columns - _width) ~/ 2;
    final inner = _width - 4;
    _filter(inner);
    final search = _message == null && lines >= 6;
    final inset = search ? 2 : 0;
    _capacity = math.max(1, math.min(12, lines - 4 - inset));
    // Keep mouse targets stationary as the pointer crosses visible rows.
    if (_message != null || _index < _first) _first = _index;
    if (_index >= _first + _capacity) _first = _index - _capacity + 1;
    _first = _first.clamp(0, math.max(0, _rows.length - _capacity)).toInt();
    if (_message != null) _index = _first;
    final start = _first;
    final int count = math.min<int>(
      _capacity,
      _message == null ? entries.length : _rows.length,
    );
    final content = <String>[];
    if (search) {
      final cursor = theme.glyphs.isAscii ? '_' : '▏';
      final field = _query.isEmpty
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
      content.add(theme.paint('> ', theme.accent) + field);
      content.add(theme.paint(theme.glyphs.frameH * inner, theme.divider));
    }
    _height = 2 + inset + math.max(count, 1);
    _top = (lines - _height) ~/ 2;
    if (_rows.isEmpty && count == 0) {
      content.add(theme.paint('No matches', theme.muted));
    }
    for (int i = start; i < start + count; i++) {
      if (i >= _rows.length) {
        content.add(i == 0 ? theme.paint('No matches', theme.muted) : '');
        continue;
      }
      final entry = _rows[i];
      final active = i == _index && _message == null;
      final marker = _message != null
          ? ''
          : active
          ? '${theme.glyphs.selector} '
          : '  ';
      final key = entry.key.isEmpty ? '' : '  ${entry.key}';
      final room = math.max(0, inner - marker.length - key.length);
      final label = Ansi.padVisible(
        Ansi.ellipsize(entry.label, room, theme.glyphs.ellipsis),
        room,
      );
      _visible[_top + 1 + content.length] = i;
      content.add(
        theme.surface(
          theme.paint(marker, theme.accent) +
              theme.paint(
                label,
                active ? '${theme.bold}${theme.textStrong}' : theme.text,
              ) +
              theme.paint(key, active ? theme.accent : theme.muted),
          active ? theme.selectionBar : theme.panel,
        ),
      );
    }
    final card = renderPanel(
      title: title,
      badge: _rows.length > _capacity
          ? '${start + 1}–${start + _capacity} / ${_rows.length}'
          : null,
      content: content,
      width: _width,
      theme: theme,
      emphasis: _message == null ? PanelEmphasis.active : PanelEmphasis.danger,
      footer: _width < 38
          ? 'Esc back'
          : reference
          ? '↑↓ scroll   Esc back'
          : '↑↓ select   Enter run   Esc back',
    );
    return modalSurface(
      base: base,
      card: card,
      columns: columns,
      lines: lines,
      theme: theme,
    );
  }
}
