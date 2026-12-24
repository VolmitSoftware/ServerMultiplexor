import 'dart:typed_data';

import '../ansi.dart';
import '../char_width.dart';
import '../theme.dart';
import 'canvas.dart';

/// How a cell is styled: the escapes in the order its row set them.
final class _Style {
  _Style(this.parts, this.ink, this.ground, this.extras);

  static const String plainInk = '\x1b[39m', plainGround = '\x1b[49m';

  /// Without the dashboard's own background, which the scene may tint.
  final List<String> parts;
  final String ink;

  /// Null on the dashboard's own background.
  final String? ground;
  final String extras;
}

/// Light behind one row, by column. A tint of -1 keeps the background as is.
typedef Backlight = ({
  int Function(int column) dots,
  int Function(int column) ink,
  int Function(int column) tint,
});

/// A finished row taken apart by column, so that a scene can pass behind its
/// text. The escapes it no longer needs are left out, which pays for the tint.
final class SceneRow {
  SceneRow(String row, this.columns, this._theme, this._gaps) {
    _read(row);
    int bare = 0;
    for (final _Style style in _styles) {
      if (style.ground == null) bare++;
    }
    clear = bare * 2 > columns;
  }

  final int columns;
  final MonitorTheme _theme;

  /// Whether this row is mostly the dashboard's own background. Tables, the
  /// console and the selection are not: they stand in front of the scene.
  late final bool clear;

  /// The columns a dot may use, one entry per column.
  final Uint8List _gaps;

  // One entry per column; the second half of a wide character is empty.
  final List<String> _glyphs = [];
  final List<_Style> _styles = [];

  static final RegExp _escape = RegExp(r'\x1b\[[0-9:;?]*[A-Za-z]');

  void _read(String row) {
    final List<String> parts = [];
    String ink = _Style.plainInk, ground = _Style.plainGround;
    _Style? style;
    int at = 0;
    void text(int end) {
      if (at == end) return;
      final _Style shown = style ??= _Style(
        [
          for (final String part in parts)
            if (part != _theme.canvas) part,
        ],
        ink,
        ground == _theme.canvas ? null : ground,
        [
          for (final String part in parts)
            if (part != ink && part != ground) part,
        ].join(),
      );
      while (at < end) {
        final int rune = row.codeUnitAt(at) & 0xfc00 == 0xd800 && at + 1 < end
            ? 0x10000 +
                  ((row.codeUnitAt(at) & 0x3ff) << 10) +
                  (row.codeUnitAt(at + 1) & 0x3ff)
            : row.codeUnitAt(at);
        int next = at + (rune > 0xffff ? 2 : 1), width = runeColumns(rune);
        if (width == 1 &&
            next < end &&
            row.codeUnitAt(next) == emojiPresentationSelector) {
          width = 2;
          next++;
        }
        final String glyph = row.substring(at, next);
        at = next;
        if (width == 0 && _glyphs.isNotEmpty) {
          int base = _glyphs.length - 1;
          while (base > 0 && _glyphs[base].isEmpty) {
            base--;
          }
          _glyphs[base] += glyph;
          continue;
        }
        for (int i = 0; i < width; i++) {
          _glyphs.add(i == 0 ? glyph : '');
          _styles.add(shown);
        }
      }
    }

    void add(String part, bool Function(String) replaces) {
      parts
        ..removeWhere(replaces)
        ..add(part);
      style = null;
    }

    for (final Match match in _escape.allMatches(row)) {
      text(match.start);
      at = match.end;
      final String escape = match[0]!;
      if (!escape.endsWith('m')) continue;
      for (final String part in _split(escape)) {
        switch (_kind(part)) {
          case _Kind.reset:
            parts.clear();
            ink = _Style.plainInk;
            ground = _Style.plainGround;
            style = null;
          case _Kind.ink:
            final String last = ink;
            add(part, (String old) => old == last);
            ink = part;
          case _Kind.ground:
            final String last = ground;
            add(part, (String old) => old == last);
            ground = part;
          case _Kind.extra:
            add(part, (String old) => old == part);
        }
      }
    }
    text(row.length);
  }

  /// One escape per attribute, since a single one may carry several.
  static Iterable<String> _split(String escape) {
    final List<String> codes = escape
        .substring(2, escape.length - 1)
        .split(';');
    final List<String> parts = [];
    for (int i = 0; i < codes.length; i++) {
      int length = 1;
      if ((codes[i] == '38' || codes[i] == '48') && i + 1 < codes.length) {
        length = codes[i + 1] == '2' ? 5 : 3;
      }
      parts.add('\x1b[${codes.skip(i).take(length).join(';')}m');
      i += length - 1;
    }
    return parts;
  }

  static _Kind _kind(String part) {
    final int? code = int.tryParse(
      part.substring(2, part.length - 1).split(RegExp('[;:]')).first,
    );
    return switch (code) {
      null || 0 => _Kind.reset,
      >= 30 && <= 39 || >= 90 && <= 97 => _Kind.ink,
      >= 40 && <= 49 || >= 100 && <= 107 => _Kind.ground,
      _ => _Kind.extra,
    };
  }

  /// This row with [light] behind it. Dots only show in the gaps.
  String compose(Backlight light, SpacePalette palette) {
    final StringBuffer out = StringBuffer();
    String ink = _Style.plainInk, extras = '';
    String? ground = _Style.plainGround;
    int tint = -1, spark = -1;
    String? dust;

    void clearStyle() {
      out.write(Ansi.reset);
      ink = _Style.plainInk;
      ground = _Style.plainGround;
      extras = '';
    }

    void backdrop(int next) {
      if (ground == null && (tint == next || palette.near(tint, next, 2))) {
        return;
      }
      out.write(next < 0 ? _theme.canvas : palette.ground(next));
      ground = null;
      tint = next;
    }

    for (int column = 0; column < _glyphs.length; column++) {
      final String glyph = _glyphs[column];
      if (glyph.isEmpty) continue;
      final _Style style = _styles[column];
      final bool bare = style.ground == null;
      final int dots = _gaps[column] == 0 ? 0 : light.dots(column);
      if (extras.isNotEmpty && extras != style.extras) clearStyle();
      if (bare) backdrop(light.tint(column));
      if (dots != 0) {
        if (!bare && ground != style.ground) {
          out.write(style.ground);
          ground = style.ground;
        }
        final int shine = light.ink(column);
        if (ink != dust || !palette.near(spark, shine, 28)) {
          spark = shine;
          ink = dust = palette.ink(shine);
          out.write(ink);
        }
        out.writeCharCode(0x2800 + dots);
        continue;
      }
      // A space shows only its background, so its ink can wait for a word.
      if (bare && glyph == ' ' && style.extras.isEmpty) {
        out.write(glyph);
        continue;
      }
      if (extras != style.extras) {
        style.parts.forEach(out.write);
        for (final (String now, String? next) in [
          (ink, style.ink),
          (ground ?? '', bare ? null : style.ground),
        ]) {
          if (next == null || now == next || style.parts.contains(next)) {
            continue;
          }
          out.write(next);
        }
      } else {
        if (!bare && ground != style.ground) out.write(style.ground);
        if (ink != style.ink) out.write(style.ink);
      }
      ink = style.ink;
      ground = style.ground;
      extras = style.extras;
      out.write(glyph);
    }
    out.write(Ansi.reset);
    return out.toString();
  }
}

enum _Kind { reset, ink, ground, extra }
