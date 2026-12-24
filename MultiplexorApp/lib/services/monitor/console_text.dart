/// Turns one raw line of server output into something a frame row can hold.
///
/// Runtime logs are raw terminal captures: every line carries a redrawn
/// prompt, cursor moves and the server's own colors. Only the colors are
/// worth keeping. Everything here is pure.
library;

import 'dart:math' as math;

import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/theme.dart';

/// The longest line kept, in characters. A longer one ends in `…`.
const int _maxCharacters = 8192;

/// The darkest a server color is shown. Minecraft's dark blue and black are
/// unreadable on the dashboard's near-black panels.
const double _minLuminance = 0.17;

/// xterm's first sixteen colors, for logs that use the basic SGR codes.
const List<int> _basicColors = <int>[
  0x000000, 0xcd3131, 0x0dbc79, 0xe5e510, 0x2472c8, 0xbc3fbc, 0x11a8cd, //
  0xe5e5e5, 0x666666, 0xf14c4c, 0x23d18b, 0xf5f543, 0x3b8eea, 0xd670d6,
  0x29b8db, 0xffffff,
];

/// Minecraft's `§0` to `§f`, which some loggers write to files unconverted.
const List<int> _sectionColors = <int>[
  0x000000, 0x0000aa, 0x00aa00, 0x00aaaa, 0xaa0000, 0xaa00aa, 0xffaa00, //
  0xaaaaaa, 0x555555, 0x5555ff, 0x55ff55, 0x55ffff, 0xff5555, 0xff55ff,
  0xffff55, 0xffffff,
];

/// [raw] with every control sequence resolved or dropped, leaving printable
/// text and SGR foreground, bold, italic and underline codes. The result
/// ends reset whenever it carries any style. At [ColorDepth.none] and
/// [ColorDepth.basic] it is plain text.
String consoleText(String raw, {ColorDepth depth = ColorDepth.truecolor}) {
  final String line = raw.contains(_editing) ? _replayEdits(raw) : raw;
  return _ConsoleTextParser(line, depth).parse();
}

final RegExp _editing = RegExp('\b|\x1B\\[[0-9]*[@CDGPX]');
final RegExp _editSteps = RegExp(
  '\x1B\\[([0-9;:?>=]*)([@-~])|\x1B[^\\[]|[\r\b]|'
  '[\uD800-\uDBFF][\uDC00-\uDFFF]|[^\x1B]',
  dotAll: true,
);

/// Plays back the cursor moves of a line editor, which rewrites its line on
/// every key, and returns the line it left with only colors in it.
String _replayEdits(String raw) {
  final List<({String style, String text})> cells =
      <({String style, String text})>[];
  String style = '';
  int cursor = 0;
  bool returned = false;

  void pad(int length) {
    while (cells.length < length) {
      cells.add((style: '', text: ' '));
    }
  }

  void put(String text) {
    if (cursor < cells.length) {
      cells[cursor] = (style: style, text: text);
    } else {
      cells.add((style: style, text: text));
    }
    cursor++;
  }

  for (final RegExpMatch step in _editSteps.allMatches(raw)) {
    final String text = step[0]!;
    final String? command = step[2];
    if (command == null) {
      if (text == '\r') {
        returned = true;
        continue;
      }
      if (text == '\b') {
        cursor = math.max(0, cursor - 1);
        continue;
      }
      if (text.startsWith('\x1B')) continue;
      if (returned) {
        cells.clear();
        cursor = 0;
        returned = false;
      }
      final int unit = text.codeUnitAt(0);
      final int width = unit < 0x300 ? 1 : Ansi.visibleLength(text);
      if (width == 0 && cursor > 0) {
        final ({String style, String text}) last = cells[cursor - 1];
        cells[cursor - 1] = (style: last.style, text: last.text + text);
        continue;
      }
      put(text);
      if (width == 2) put('');
      continue;
    }
    if (command == 'm') {
      style = text == '\x1B[m' || text == '\x1B[0m' ? '' : style + text;
      continue;
    }
    final int count = int.tryParse(step[1]!) ?? 0;
    final int amount = math.min(math.max(1, count), _maxCharacters);
    switch (command) {
      case 'C':
        cursor += amount;
        pad(cursor);
      case 'D':
        cursor = math.max(0, cursor - amount);
      case 'G':
        cursor = amount - 1;
        pad(cursor);
      case 'K':
        if (returned || count == 2) {
          cells.clear();
          cursor = 0;
        } else if (count == 1) {
          for (int i = 0; i < math.min(cursor + 1, cells.length); i++) {
            cells[i] = (style: '', text: ' ');
          }
        } else if (cursor < cells.length) {
          cells.length = cursor;
        }
      case 'P':
        cells.removeRange(cursor, math.min(cursor + amount, cells.length));
      case '@':
        cells.insertAll(cursor, <({String style, String text})>[
          for (int i = 0; i < amount; i++) (style: style, text: ' '),
        ]);
      case 'X':
        for (int i = cursor; i < math.min(cursor + amount, cells.length); i++) {
          cells[i] = (style: style, text: ' ');
        }
    }
  }
  final StringBuffer out = StringBuffer();
  String written = '';
  for (final ({String style, String text}) cell in cells) {
    if (cell.style != written) {
      out.write('\x1B[0m${cell.style}');
      written = cell.style;
    }
    out.write(cell.text);
  }
  return out.toString();
}

/// [text] broken into rows of at most [width] columns, at a space when one
/// is near the edge. Colors carry over and rows after the first are indented.
List<String> wrapConsoleText(String text, int width) {
  if (Ansi.visibleLength(text) <= width) return <String>[text];
  final int indent = width > 24 ? 2 : 0;
  final List<String> rows = <String>[];
  String row = '';
  String style = '';
  int columns = 0;
  ({String row, String style, int next})? space;
  int index = 0;
  void finish(String text, String style) {
    rows.add(style.isEmpty ? text : '$text${Ansi.reset}');
    row = ' ' * indent + style;
    columns = indent;
    space = null;
  }

  while (index < text.length) {
    if (text.codeUnitAt(index) == 0x1b) {
      final int end = text.indexOf('m', index) + 1;
      if (end <= index) break;
      final String code = text.substring(index, end);
      style = code == Ansi.reset ? '' : style + code;
      row += code;
      index = end;
      continue;
    }
    int next = index + 1;
    final int unit = text.codeUnitAt(index);
    if (unit >= 0xd800 && unit <= 0xdbff && next < text.length) next++;
    // Marks and emoji selectors stay with the character they change.
    while (next < text.length &&
        text.codeUnitAt(next) >= 0x300 &&
        Ansi.visibleLength(text[next]) == 0) {
      next++;
    }
    final String glyph = text.substring(index, next);
    final int size = Ansi.visibleLength(glyph);
    if (columns + size > width && columns > indent) {
      final ({String row, String style, int next})? at = space;
      if (at != null) {
        index = at.next;
        style = at.style;
        finish(at.row, at.style);
      } else {
        finish(row, style);
      }
      continue;
    }
    if (glyph == ' ' && columns > width * 0.6) {
      space = (row: row, style: style, next: next);
    }
    row += glyph;
    columns += size;
    index = next;
  }
  if (columns > indent) finish(row, style);
  return rows;
}

/// [text] with [on] and [off] around every match of [query], ignoring case.
String highlightConsoleText(
  String text,
  String query, {
  required String on,
  required String off,
}) {
  if (query.isEmpty || on.isEmpty) return text;
  final String plain = Ansi.strip(text).toLowerCase();
  final String wanted = query.toLowerCase();
  int match = plain.indexOf(wanted);
  if (match < 0) return text;
  final StringBuffer out = StringBuffer();
  int position = 0;
  int index = 0;
  while (index < text.length) {
    if (text.codeUnitAt(index) == 0x1b) {
      final int end = text.indexOf('m', index) + 1;
      if (end <= index) break;
      out.write(text.substring(index, end));
      // The code may have been a reset, which would end the highlight too.
      if (match >= 0 && position > match) out.write(on);
      index = end;
      continue;
    }
    if (position == match) out.write(on);
    out.write(text[index++]);
    position++;
    if (match >= 0 && position == match + wanted.length) {
      out.write(off);
      match = plain.indexOf(wanted, position);
    }
  }
  return out.toString();
}

final class _ConsoleTextParser {
  _ConsoleTextParser(this.raw, this.depth);

  final String raw;
  final ColorDepth depth;
  final StringBuffer _out = StringBuffer();
  int _characters = 0;
  int? _color;
  bool _bold = false;
  bool _italic = false;
  bool _underline = false;
  String _written = '';
  bool _returned = false;

  bool get _styled =>
      depth == ColorDepth.truecolor || depth == ColorDepth.ansi256;

  String parse() {
    int index = 0;
    while (index < raw.length) {
      final int unit = raw.codeUnitAt(index);
      if (unit == 0x1b) {
        index = _escape(index + 1);
        continue;
      }
      if (unit == 0x9b) {
        index = _csi(index + 1);
        continue;
      }
      if (unit == 0x0d) {
        // The prompt is drawn first and then overwritten by the log line.
        _returned = true;
        index++;
        continue;
      }
      if (unit == 0xa7 && index + 1 < raw.length) {
        if (_sectionCode(raw.codeUnitAt(index + 1))) {
          index += 2;
          continue;
        }
      }
      if (_characters >= _maxCharacters) {
        _out.write('…');
        break;
      }
      index = _printable(unit, index);
    }
    if (_written.isNotEmpty) _out.write('\x1B[0m');
    return _out.toString();
  }

  int _printable(int unit, int index) {
    int rune = unit;
    int next = index + 1;
    if (unit >= 0xd800 && unit <= 0xdbff && next < raw.length) {
      final int low = raw.codeUnitAt(next);
      if (low >= 0xdc00 && low <= 0xdfff) {
        rune = 0x10000 + ((unit - 0xd800) << 10) + (low - 0xdc00);
        next++;
      }
    }
    if (rune == 0x09) {
      _write('    ');
    } else if (!_hidden(rune)) {
      _write(String.fromCharCode(rune));
    }
    return next;
  }

  static bool _hidden(int rune) =>
      rune < 0x20 ||
      (rune >= 0x7f && rune <= 0x9f) ||
      (rune >= 0x200b && rune <= 0x200f) ||
      (rune >= 0x202a && rune <= 0x202e) ||
      (rune >= 0x2060 && rune <= 0x206f) ||
      rune == 0xfeff;

  void _write(String text) {
    if (_returned) _restart();
    if (_styled) {
      final String style = _style();
      if (style != _written) {
        if (_written.isNotEmpty) _out.write('\x1B[0m');
        _out.write(style);
        _written = style;
      }
    }
    _out.write(text);
    _characters += text.length;
  }

  void _restart() {
    _returned = false;
    _out.clear();
    _written = '';
    _characters = 0;
  }

  String _style() {
    final int? color = _color;
    if (color == null && !_bold && !_italic && !_underline) return '';
    final List<String> codes = <String>[
      if (_bold) '1',
      if (_italic) '3',
      if (_underline) '4',
      if (color != null) _foreground(_legible(color)),
    ];
    return '\x1B[${codes.join(';')}m';
  }

  String _foreground(int color) {
    final int red = color >> 16;
    final int green = (color >> 8) & 0xff;
    final int blue = color & 0xff;
    if (depth == ColorDepth.truecolor) return '38;2;$red;$green;$blue';
    int cube(int value) => value < 48 ? 0 : ((value - 35) ~/ 40).clamp(1, 5);
    return '38;5;${16 + 36 * cube(red) + 6 * cube(green) + cube(blue)}';
  }

  int _escape(int index) {
    if (index >= raw.length) return index;
    final int introducer = raw.codeUnitAt(index);
    if (introducer == 0x5b) return _csi(index + 1);
    const Set<int> strings = <int>{0x50, 0x58, 0x5d, 0x5e, 0x5f};
    if (!strings.contains(introducer)) return index + 1;
    int end = index + 1;
    while (end < raw.length) {
      final int unit = raw.codeUnitAt(end++);
      if (unit == 0x07 || unit == 0x9c) return end;
      if (unit == 0x1b && end < raw.length && raw.codeUnitAt(end) == 0x5c) {
        return end + 1;
      }
    }
    return end;
  }

  int _csi(int start) {
    int end = start;
    while (end < raw.length) {
      final int unit = raw.codeUnitAt(end);
      if (unit >= 0x40 && unit <= 0x7e) {
        final String parameters = raw.substring(start, end);
        if (unit == 0x6d) {
          _sgr(parameters);
        } else if (unit == 0x4b && _returned) {
          _restart();
        }
        return end + 1;
      }
      end++;
    }
    return end;
  }

  void _sgr(String parameters) {
    if (!RegExp(r'^[0-9;:]*$').hasMatch(parameters)) return;
    final List<int> codes = parameters
        .split(RegExp('[;:]'))
        .map((String code) => int.tryParse(code) ?? 0)
        .toList(growable: false);
    for (int index = 0; index < codes.length; index++) {
      final int code = codes[index];
      switch (code) {
        case 0:
          _resetStyle();
        case 1:
          _bold = true;
        case 3:
          _italic = true;
        case 4:
          _underline = true;
        case 22:
          _bold = false;
        case 23:
          _italic = false;
        case 24:
          _underline = false;
        case 39:
          _color = null;
        case 38 || 48:
          final int mode = index + 1 < codes.length ? codes[index + 1] : 0;
          final int length = mode == 2
              ? 4
              : mode == 5
              ? 2
              : 1;
          if (code == 38 && index + length < codes.length) {
            if (mode == 2) {
              _color =
                  (codes[index + 2].clamp(0, 255) << 16) |
                  (codes[index + 3].clamp(0, 255) << 8) |
                  codes[index + 4].clamp(0, 255);
            } else if (mode == 5) {
              _color = _indexed(codes[index + 2].clamp(0, 255));
            }
          }
          index += length;
        case >= 30 && <= 37:
          _color = _basicColors[code - 30];
        case >= 90 && <= 97:
          _color = _basicColors[code - 82];
      }
    }
  }

  bool _sectionCode(int unit) {
    final String code = String.fromCharCode(unit).toLowerCase();
    final int color = '0123456789abcdef'.indexOf(code);
    if (color >= 0) {
      _resetStyle();
      _color = _sectionColors[color];
      return true;
    }
    switch (code) {
      case 'l':
        _bold = true;
      case 'o':
        _italic = true;
      case 'n':
        _underline = true;
      case 'r':
        _resetStyle();
      case 'k' || 'm':
        break;
      default:
        return false;
    }
    return true;
  }

  void _resetStyle() {
    _color = null;
    _bold = false;
    _italic = false;
    _underline = false;
  }

  static int _indexed(int index) {
    if (index < 16) return _basicColors[index];
    if (index >= 232) {
      final int level = 8 + (index - 232) * 10;
      return (level << 16) | (level << 8) | level;
    }
    int channel(int step) => step == 0 ? 0 : 55 + step * 40;
    final int cube = index - 16;
    return (channel(cube ~/ 36) << 16) |
        (channel(cube ~/ 6 % 6) << 8) |
        channel(cube % 6);
  }

  /// Lifts a dark color toward white until it reads on the panel.
  static int _legible(int color) {
    double red = (color >> 16) / 255;
    double green = ((color >> 8) & 0xff) / 255;
    double blue = (color & 0xff) / 255;
    double luminance() =>
        0.2126 * red * red + 0.7152 * green * green + 0.0722 * blue * blue;
    while (luminance() < _minLuminance) {
      red += (1 - red) * 0.12;
      green += (1 - green) * 0.12;
      blue += (1 - blue) * 0.12;
    }
    int byte(double value) => (value * 255).round();
    return (byte(red) << 16) | (byte(green) << 8) | byte(blue);
  }
}
