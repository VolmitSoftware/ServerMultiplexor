import 'char_width.dart';

/// ANSI styling helpers shared by the interactive UI.
class Ansi {
  Ansi._();

  static const String reset = '\x1B[0m';
  static const String bold = '\x1B[1m';
  static const String dim = '\x1B[2m';
  static const String inverse = '\x1B[7m';
  static const String red = '\x1B[31m';
  static const String green = '\x1B[32m';
  static const String yellow = '\x1B[33m';
  static const String blue = '\x1B[34m';
  static const String magenta = '\x1B[35m';
  static const String cyan = '\x1B[36m';
  static const String gray = '\x1B[90m';
  static const String eraseLine = '\x1B[2K';
  static const String eraseToEnd = '\x1B[0K';
  static const String eraseScreen = '\x1B[2J';

  /// Deep blue background used for the selected menu row (256-color).
  static const String bgHighlight = '\x1B[48;5;23m';
  static const String bgDefault = '\x1B[49m';

  /// Foreground escape sequence for the 256-color palette [index] (0-255).
  static String fg256(int index) => '\x1B[38;5;${index}m';

  /// Foreground escape sequence for a truecolor RGB triple.
  static String fgRgb(int r, int g, int b) => '\x1B[38;2;$r;$g;${b}m';

  static String style(String text, String codes) => '$codes$text$reset';

  /// Terminal columns [text] occupies, ignoring ANSI escape sequences: wide
  /// characters count two, combining marks and zero-width characters none.
  static int visibleLength(String text) {
    final int length = text.length;
    int columns = 0;
    int i = 0;
    while (i < length) {
      final int unit = text.codeUnitAt(i);
      if (unit == 0x1B) {
        final int end = _escapeEnd(text, i);
        if (end > i) {
          i = end;
          continue;
        }
      }
      int width = 1;
      int next = i + 1;
      if (unit >= 0x7F) {
        final int rune = _runeAt(text, i, length);
        width = runeColumns(rune);
        next = rune > 0xFFFF ? i + 2 : i + 1;
      }
      if (width == 1 && _emojiSelectorAt(text, next, length)) {
        width = 2;
        next++;
      }
      columns += width;
      i = next;
    }
    return columns;
  }

  /// CSI sequences with numeric parameters; [_escapeEnd] matches the same.
  static final RegExp _ansiPattern = RegExp(r'\x1B\[[0-9:;?]*[A-Za-z]');

  static String strip(String text) => text.replaceAll(_ansiPattern, '');

  /// Pads [text] to [width] visible columns, accounting for ANSI codes.
  static String padVisible(String text, int width) {
    final int visible = visibleLength(text);
    if (visible >= width) {
      return text;
    }
    return text + ' ' * (width - visible);
  }

  /// Clips [text] to at most [width] visible columns, keeping escape
  /// sequences intact. Prevents soft-wrapped rows from corrupting in-place
  /// menu repaints. A wide character that would straddle the edge becomes a
  /// space, and a reset is appended only when styled text was clipped.
  static String clipVisible(String text, int width) {
    if (visibleLength(text) <= width) {
      return text;
    }
    if (width <= 0) {
      return '';
    }
    // The result is always a prefix of [text]: find where it ends.
    final int length = text.length;
    int visible = 0;
    int i = 0;
    int pad = 0;
    bool sawEscape = false;
    while (i < length) {
      final int unit = text.codeUnitAt(i);
      if (unit == 0x1B) {
        final int end = _escapeEnd(text, i);
        if (end > i) {
          if (visible >= width) {
            break;
          }
          sawEscape = true;
          i = end;
          continue;
        }
      }
      int columns = 1;
      int next = i + 1;
      if (unit >= 0x7F) {
        final int rune = _runeAt(text, i, length);
        columns = runeColumns(rune);
        next = rune > 0xFFFF ? i + 2 : i + 1;
      }
      // Taken with its base, VS16 pads at the edge like any wide character
      // instead of leaving the base behind in text presentation.
      if (columns == 1 && _emojiSelectorAt(text, next, length)) {
        columns = 2;
        next++;
      }
      // Zero-width marks past the edge still belong to the last kept
      // character, so only a character that takes columns can end the run.
      if (columns > 0 && visible + columns > width) {
        pad = width - visible;
        break;
      }
      visible += columns;
      i = next;
    }
    final StringBuffer out = StringBuffer(text.substring(0, i));
    if (pad > 0) {
      out.write(' ' * pad);
    }
    if (sawEscape) {
      out.write(reset);
    }
    return out.toString();
  }

  /// Skip whole display cells in unstyled text. When an overlay bisects a
  /// wide glyph, leave its uncovered half blank.
  static String skipPlainColumns(String text, int width) {
    var offset = 0;
    var remaining = width;
    while (offset < text.length) {
      final rune = _runeAt(text, offset, text.length);
      var columns = runeColumns(rune);
      var next = offset + (rune > 0xffff ? 2 : 1);
      if (columns == 1 && _emojiSelectorAt(text, next, text.length)) {
        columns = 2;
        next++;
      }
      if (remaining <= 0 && columns > 0) break;
      remaining -= columns;
      offset = next;
    }
    return (remaining < 0 ? ' ' : '') + text.substring(offset);
  }

  /// [text] without its first [width] columns, painted as it was: the styles
  /// still open at the cut are opened again.
  static String skipVisible(String text, int width) {
    final StringBuffer open = StringBuffer();
    int offset = 0;
    int visible = 0;
    while (offset < text.length) {
      final int end = _escapeEnd(text, offset);
      if (text.codeUnitAt(offset) == 0x1B && end > offset) {
        final String code = text.substring(offset, end);
        if (code == reset) {
          open.clear();
        } else {
          open.write(code);
        }
        offset = end;
        continue;
      }
      final int rune = _runeAt(text, offset, text.length);
      int columns = runeColumns(rune);
      int next = offset + (rune > 0xFFFF ? 2 : 1);
      if (columns == 1 && _emojiSelectorAt(text, next, text.length)) {
        columns = 2;
        next++;
      }
      if (visible >= width && columns > 0) break;
      visible += columns;
      offset = next;
    }
    final String half = visible > width ? ' ' * (visible - width) : '';
    return '$open$half${text.substring(offset)}';
  }

  /// [text] clipped to [width] columns, ending in [marker] when anything was
  /// cut so a truncated line does not read as complete.
  static String ellipsize(String text, int width, String marker) {
    if (visibleLength(text) <= width) {
      return text;
    }
    final int markerWidth = visibleLength(marker);
    if (width <= markerWidth) {
      return clipVisible(text, width);
    }
    return '${clipVisible(text, width - markerWidth)}$marker';
  }

  /// Erases a line of [visible] columns that soft-wrapped at [columns],
  /// leaving the cursor at column 1 of its first row. A line that exactly
  /// fills its last row leaves the cursor pending on that row, not below it.
  static String eraseWrapped(int visible, int columns) {
    final int rows = visible <= 0 || columns <= 0
        ? 1
        : (visible + columns - 1) ~/ columns;
    return '\r$eraseLine${'\x1B[1A$eraseLine' * (rows - 1)}';
  }

  /// End of the CSI sequence starting at [start], or [start] when the ESC
  /// there does not open one.
  static int _escapeEnd(String text, int start) {
    final int length = text.length;
    if (start + 1 >= length || text.codeUnitAt(start + 1) != 0x5B) {
      return start;
    }
    int i = start + 2;
    while (i < length) {
      final int unit = text.codeUnitAt(i);
      if ((unit >= 0x30 && unit <= 0x3B) || unit == 0x3F) {
        i++;
        continue;
      }
      if ((unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A)) {
        return i + 1;
      }
      return start;
    }
    return start;
  }

  static bool _emojiSelectorAt(String text, int index, int length) =>
      index < length && text.codeUnitAt(index) == emojiPresentationSelector;

  /// The code point at [index], joining a surrogate pair. A lone surrogate is
  /// returned as is.
  static int _runeAt(String text, int index, int length) {
    final int unit = text.codeUnitAt(index);
    if (unit >= 0xD800 && unit <= 0xDBFF && index + 1 < length) {
      final int low = text.codeUnitAt(index + 1);
      if (low >= 0xDC00 && low <= 0xDFFF) {
        return 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00);
      }
    }
    return unit;
  }
}
