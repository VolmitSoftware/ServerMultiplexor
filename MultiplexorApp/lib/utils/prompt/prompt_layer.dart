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
  PromptLayer(this.base, this.theme);
  final List<String> base;

  /// How the workspace below is drawn.
  final MonitorTheme theme;
  final _notes = <String>[];
  static final _key = Object();
  static PromptLayer? get current => Zone.current[_key] as PromptLayer?;
  static Future<T> over<T>(
    List<String> rows,
    Future<T> Function() flow, {
    MonitorTheme? theme,
  }) => runZoned(
    flow,
    zoneValues: {_key: PromptLayer(rows, theme ?? MonitorTheme.cached)},
  );

  static final _placeKey = Object();

  /// Runs [flow] with the name of the other machine it works on. Every dialog
  /// and result of the flow carries it.
  static Future<T> at<T>(String place, Future<T> Function() flow) =>
      runZoned(flow, zoneValues: {_placeKey: place});

  /// The other machine the running flow works on, null for this computer.
  static String? get place => Zone.current[_placeKey] as String?;

  /// How [place] looks in the corner of a dialog.
  static String? placeBadge(MonitorTheme theme) => switch (place) {
    null => null,
    final String name => theme.paint(name, theme.accent),
  };

  void note(String text) {
    if (_notes.length < 100) _notes.add(text);
  }

  void clear() => _notes.clear();

  /// A long report or a large review stays in the terminal transcript.
  /// Never put a dialog on top of a warning it cannot display in full, or of
  /// the [question] it asks.
  PromptDialog? dialog({String? question, bool consume = true}) {
    final io = TermIo.instance;
    final messages = [..._notes];
    if (consume) clear();
    if (!io.hasTerminal ||
        io.altScreenActive ||
        io.terminalColumns < 30 ||
        io.terminalLines < 9 ||
        messages.length >= 100) {
      return null;
    }
    final columns = io.terminalColumns;
    final rows = PromptDialog.wrap([...messages, ?question], columns);
    return rows.length <= io.terminalLines - 8
        ? PromptDialog(base, messages, theme)
        : null;
  }
}

final class PromptDialog {
  PromptDialog(this.base, this.messages, [MonitorTheme? theme])
    : _theme = theme ?? MonitorTheme.cached;
  final List<String> base, messages;
  final MonitorTheme _theme;
  String? _last;
  bool _active = false;
  bool _ownsSignalWatch = false;
  bool needsResize = false;
  int _columns = 0, _lines = 0;
  int top = 0, left = 0, height = 0, width = 0;
  bool outside(int row, int col) =>
      row <= top || row > top + height || col <= left || col > left + width;

  static int cardWidth(int columns) => math.min(72, math.max(1, columns - 4));

  List<String> notes(int columns) => wrap(messages, columns);

  /// [messages] as plain rows that fit the card.
  static List<String> wrap(List<String> messages, int columns) {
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
      theme: _theme,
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
