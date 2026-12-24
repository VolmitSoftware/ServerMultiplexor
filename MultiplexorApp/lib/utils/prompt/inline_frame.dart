import 'dart:io';

import '../terminal/ansi.dart';
import '../terminal/term_io.dart';
import '../terminal/theme.dart';

/// First screen row a frame of [frameHeight] rows may start on so that the
/// whole frame stays on screen. Repaints address rows absolutely, so a frame
/// that hangs off the bottom would otherwise scroll the terminal and move
/// itself out from under the next repaint.
///
/// A frame taller than the screen cannot fit at all; it is pinned to the top
/// and its tail is cut off rather than corrupting the rows above it.
int clampFrameTop({
  required int desiredTop,
  required int frameHeight,
  required int terminalLines,
}) {
  final int lastPossible = terminalLines - frameHeight + 1;
  final int top = desiredTop > lastPossible ? lastPossible : desiredTop;
  return top < 1 ? 1 : top;
}

/// First row to erase above a frame about to be redrawn at [top], so stale
/// copies of the frame's head do not pile up.
///
/// While nothing else writes to the terminal ([displaced] false) there is
/// nothing above the frame to clean. Foreign output either pushes the frame
/// down — the rows it vacated, `[previousTop, top)`, are stale — or, when the
/// cursor is already on the last screen row, scrolls the terminal, which slides
/// a partial copy of the frame above [top]. That copy can be up to
/// [frameHeight] rows tall, and the rows it scrolled over are gone regardless.
int staleBandTop({
  required int top,
  required int? previousTop,
  required int frameHeight,
  required bool displaced,
  required bool cursorAtBottom,
}) {
  if (displaced && cursorAtBottom) {
    final int band = top - frameHeight;
    return band < 1 ? 1 : band;
  }
  final int previous = previousTop ?? top;
  return previous < top ? previous : top;
}

/// Last row to erase below a frame about to be redrawn at [top]: when foreign
/// output moved the frame up, its previous copy left a tail below the new
/// position. Returns a row before `top + frameHeight` when there is nothing to
/// erase.
int staleBandBottom({
  required int top,
  required int? previousTop,
  required int frameHeight,
  required int terminalLines,
  required bool displaced,
}) {
  if (!displaced || previousTop == null || previousTop <= top) {
    return top + frameHeight - 1;
  }
  final int tail = previousTop + frameHeight - 1;
  return tail > terminalLines ? terminalLines : tail;
}

/// The cursor moves that erase a frame of [frameHeight] rows when the terminal
/// does not report a cursor position, starting from where a draw parks the
/// cursor: column 1 of the frame's last row.
///
/// [up] reaches the frame's first row, [erase] rows are then erased downward
/// (each erase advances a row), and [back] returns to the first row.
({int up, int erase, int back}) frameClearMoves({required int frameHeight}) =>
    (up: frameHeight - 1, erase: frameHeight, back: frameHeight);

/// A card drawn in the scrollback, below whatever was printed before it, and
/// redrawn in place.
class InlineFrame {
  final TermIo _io = TermIo.instance;

  /// Rows the last draw wrote, which is what [clear] has to erase.
  int _height = 0;

  /// Screen row the frame's first line occupies. Null before the first draw
  /// and while the terminal has not answered a cursor-position query, in which
  /// case repaints fall back to relative cursor moves.
  int? top;

  /// Where the last draw parked the cursor: column 1 of the frame's last row.
  /// Any other position means something else wrote to the terminal since, so
  /// the frame is no longer where it was drawn.
  int? _restingRow;
  bool _cursorReportsWork = true;

  // A resize reflows every row the terminal is holding, so nothing on screen
  // can be trusted and the frame is redrawn on a cleared screen.
  int _columns = 0;
  int _lines = 0;

  /// Draws [rows], over the previous copy when there is one.
  void draw(List<String> rows, MonitorTheme theme) {
    final List<String> surfaced = <String>[
      for (final String row in rows) theme.surface(row, theme.panel),
    ];
    final bool resized =
        _height > 0 &&
        (_columns != _io.terminalColumns || _lines != _io.terminalLines);
    _columns = _io.terminalColumns;
    _lines = _io.terminalLines;
    final int previousHeight = _height;
    _height = rows.length;
    if (previousHeight == 0) {
      _drawFirst(surfaced);
    } else {
      _redraw(surfaced, previousHeight, resized);
    }
  }

  /// Writes [rows] downward from the cursor's current row and leaves the
  /// cursor on the last one. There is deliberately no trailing newline: a
  /// newline on the bottom screen row scrolls the terminal, which would move
  /// the frame out from under the next repaint.
  void _writeFromCursor(List<String> rows) {
    stdout.write(
      rows.map((String row) => '\r${Ansi.eraseLine}$row').join('\n'),
    );
  }

  /// Cursor position, or null once the terminal has proven it does not report
  /// one (queries are not retried after that).
  TermCursor? _cursor() {
    if (!_cursorReportsWork) return null;
    final TermCursor? at = _io.cursorPosition();
    _cursorReportsWork = at != null;
    return at;
  }

  /// Parking the cursor at column 1 of the last row makes the resting position
  /// exact: it does not depend on how wide the terminal renders the glyphs in
  /// that row, so a position that differs on the next query really does mean
  /// foreign output landed in the frame.
  void _park(int first) {
    top = first;
    _restingRow = first + _height - 1;
    stdout.write('\x1B[$_restingRow;1H');
  }

  void _drawFirst(List<String> rows) {
    _writeFromCursor(rows);
    final TermCursor? at = _cursor();
    if (at != null) _park(at.row - rows.length + 1);
  }

  // Re-measure on every repaint. The cursor is the only record of where the
  // frame actually sits, so anything that wrote to the terminal in between —
  // subprocess output, an error trace, a scroll, a resize — is absorbed here
  // instead of smearing stale copies of the frame down the screen.
  void _redraw(List<String> rows, int previousHeight, bool resized) {
    final TermCursor? at = _cursor();
    if (at == null) {
      // Relative fallback: climb to the old frame's top, draw over it, and
      // blank whatever of a taller old frame is left below.
      if (previousHeight > 1) stdout.write('\x1B[${previousHeight - 1}A');
      _writeFromCursor(rows);
      final int leftover = previousHeight - rows.length;
      if (leftover > 0) {
        stdout.write('${'\n\r${Ansi.eraseLine}' * leftover}\x1B[${leftover}A');
      }
      return;
    }
    final bool displaced = resized || at.row != _restingRow || at.col != 1;
    final int first = clampFrameTop(
      desiredTop: at.row - rows.length + 1,
      frameHeight: rows.length,
      terminalLines: _lines,
    );
    final StringBuffer out = StringBuffer();
    if (resized) {
      out.write(Ansi.eraseScreen);
    } else {
      final int bandTop = staleBandTop(
        top: first,
        previousTop: top,
        frameHeight: rows.length,
        displaced: displaced,
        cursorAtBottom: at.row >= _lines,
      );
      final int bandBottom = staleBandBottom(
        top: first,
        previousTop: top,
        frameHeight: rows.length,
        terminalLines: _lines,
        displaced: displaced,
      );
      for (int row = bandTop; row < first; row++) {
        out.write('\x1B[$row;1H${Ansi.eraseLine}');
      }
      for (int row = first + rows.length; row <= bandBottom; row++) {
        out.write('\x1B[$row;1H${Ansi.eraseLine}');
      }
    }
    for (final (int index, String row) in rows.indexed) {
      out.write('\x1B[${first + index};1H${Ansi.eraseLine}$row');
    }
    stdout.write(out.toString());
    _park(first);
  }

  /// Clears the screen, so the next draw starts from its first row.
  void reset() {
    stdout.write('${Ansi.eraseScreen}\x1B[H');
    top = null;
    _restingRow = null;
    _height = 0;
  }

  /// Erases the frame, leaving the cursor on the row its top border occupied
  /// so the caller can print its own line in the frame's place.
  void clear() {
    if (_height == 0) return;
    final StringBuffer out = StringBuffer();
    final int? first = top;
    if (first == null) {
      final ({int up, int erase, int back}) moves = frameClearMoves(
        frameHeight: _height,
      );
      out.write('\r');
      if (moves.up > 0) out.write('\x1B[${moves.up}A');
      out
        ..write('\r${Ansi.eraseLine}\x1B[1B' * moves.erase)
        ..write('\x1B[${moves.back}A');
    } else {
      for (int row = first; row < first + _height; row++) {
        out.write('\x1B[$row;1H${Ansi.eraseLine}');
      }
      out.write('\x1B[$first;1H');
    }
    _height = 0;
    stdout.write(out.toString());
  }
}
