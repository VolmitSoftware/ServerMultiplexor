import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import '../terminal/ansi.dart';
import '../terminal/frame_patch.dart';
import '../terminal/modal_surface.dart';
import '../terminal/term_io.dart';
import '../terminal/theme.dart';

/// A nested workspace (e.g. Projects) supplies its own frozen backdrop.
/// Inheriting it through the flow keeps standalone CLI prompts independent.
final class PromptLayer {
  PromptLayer(this.base);
  final List<String> base;
  final _notes = <String>[];
  static final _key = Object();
  static PromptLayer? get current => Zone.current[_key] as PromptLayer?;
  static Future<T> over<T>(List<String> rows, Future<T> Function() flow) =>
      runZoned(flow, zoneValues: {_key: PromptLayer(rows)});

  void note(String text) {
    if (_notes.length < 100) _notes.add(text);
  }

  void clear() => _notes.clear();

  /// A long report or a large review stays in the terminal transcript.
  /// Never put a dialog on top of a warning it cannot display in full.
  PromptDialog? dialog({List<String> extra = const [], bool consume = true}) {
    final io = TermIo.instance;
    final messages = [..._notes, ...extra];
    if (consume) clear();
    if (!io.hasTerminal ||
        io.altScreenActive ||
        io.terminalColumns < 30 ||
        io.terminalLines < 9 ||
        messages.length >= 100) {
      return null;
    }
    final dialog = PromptDialog(base, messages);
    return dialog.notes(io.terminalColumns).length <= io.terminalLines - 8
        ? dialog
        : null;
  }
}

final class PromptDialog {
  PromptDialog(this.base, this.messages);
  final List<String> base, messages;
  String? _last;
  bool _active = false;
  bool _ownsSignalWatch = false;
  bool needsResize = false;
  int _columns = 0, _lines = 0;
  int top = 0, left = 0, height = 0, width = 0;
  bool outside(int row, int col) =>
      row <= top || row > top + height || col <= left || col > left + width;

  static int cardWidth(int columns) => math.min(72, math.max(1, columns - 4));

  List<String> notes(int columns) {
    final room = math.max(2, cardWidth(columns) - 4);
    final rows = <String>[];
    for (final message in messages) {
      for (final line in Ansi.strip(message).split('\n')) {
        var text = line.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
        while (Ansi.visibleLength(text) > room) {
          final prefix = Ansi.clipVisible(text, room);
          // clipVisible pads a split double-width glyph with a space.
          // Advance by the unpadded substring so that glyph moves intact.
          final space = prefix.lastIndexOf(' ');
          final cut =
              space > 0 &&
                  (space > prefix.length ~/ 2 || !text.startsWith(prefix))
              ? space
              : prefix.length;
          final part = prefix.substring(0, cut);
          rows.add(part);
          text = text.substring(part.length).trimLeft();
        }
        rows.add(text);
      }
    }
    return rows;
  }

  void draw(
    List<String> card, {
    bool force = false,
    int? cursorRow,
    int? cursorColumn,
  }) {
    final io = TermIo.instance;
    final columns = io.terminalColumns, lines = io.terminalLines;
    final theme = MonitorTheme.cached;
    force = force || columns != _columns || lines != _lines;
    _columns = columns;
    _lines = lines;
    needsResize = columns < 30 || card.length > lines;
    if (needsResize) {
      card = [Ansi.clipVisible('Resize or press Esc', columns)];
      cursorRow = null;
    }
    width = Ansi.visibleLength(card.first).clamp(0, columns);
    height = card.length;
    left = (columns - width) ~/ 2;
    top = math.max(0, (lines - height) ~/ 2);
    final next = modalSurface(
      base: base,
      card: card,
      columns: columns,
      lines: lines,
      theme: theme,
    ).join('\n');
    final patch = renderTerminalPatch(
      previous: _last,
      next: next,
      forceFull: force,
    );
    _last = next;
    final out = StringBuffer();
    if (!_active) {
      _ownsSignalWatch = io.installSignalRestore();
      io.altScreenActive = true;
      _active = true;
      out.write('\x1b[?1049h\x1b[?25l');
    }
    out.write(patch.replaceAll('\n', '\r\n'));
    if (cursorRow != null && cursorColumn != null) {
      out.write(
        '\x1b[${top + cursorRow + 1};${left + cursorColumn + 1}H\x1b[?25h',
      );
    }
    stdout.write(synchronizeTerminalPatch(out.toString()));
  }

  void close() {
    if (!_active) return;
    _active = false;
    _last = null;
    final io = TermIo.instance;
    if (_ownsSignalWatch) {
      io.restoreTerminal();
      return;
    }
    io.altScreenActive = false;
    stdout.write('\x1b[0m\x1b[?1049l');
  }
}
