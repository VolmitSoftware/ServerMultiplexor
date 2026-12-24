import 'dart:math' as math;
import 'dart:typed_data';

import '../ansi.dart';
import '../theme.dart';

int rgb(int red, int green, int blue) => red << 16 | green << 8 | blue;

/// [from] moved toward [to] by [amount], 0 to 1.
int blend(int from, int to, double amount) {
  final int a = (amount * 256).round().clamp(0, 256);
  int mix(int shift) {
    final int start = from >> shift & 255;
    return start + (((to >> shift & 255) - start) * a >> 8);
  }

  return rgb(mix(16), mix(8), mix(0));
}

/// A colour at [amount] of its brightness.
int dimmed(int color, double amount) => blend(0, color, amount);

bool _close(int a, int b, int tolerance) =>
    ((a >> 16) - (b >> 16)).abs() <= tolerance &&
    ((a >> 8 & 255) - (b >> 8 & 255)).abs() <= tolerance &&
    ((a & 255) - (b & 255)).abs() <= tolerance;

/// Brightness as the eye weighs it, 0 to 2550.
int brightnessOf(int color) =>
    3 * (color >> 16) + 6 * (color >> 8 & 255) + (color & 255);

/// The colour behind an entry of the 256-colour palette, from 16 up.
int indexedColor(int index) {
  if (index >= 232) return (8 + (index - 232) * 10) * 0x010101;
  int step(int n) => n == 0 ? 0 : 55 + n * 40;
  return rgb(
    step((index - 16) ~/ 36),
    step((index - 16) ~/ 6 % 6),
    step((index - 16) % 6),
  );
}

/// Sine and cosine for angles counted in 4096ths of a turn.
abstract final class Turn {
  static const int steps = 4096, mask = steps - 1;
  static final Float32List sin = Float32List.fromList([
    for (int i = 0; i < steps + steps ~/ 4; i++)
      math.sin(i * 2 * math.pi / steps),
  ]);
  static final Float32List cos = Float32List.sublistView(sin, steps ~/ 4);

  static int of(double radians) =>
      (radians * steps / (2 * math.pi)).round() & mask;
}

/// A repeatable value for one cell, so stars keep their place on a resize.
int cellHash(int x, int y) {
  int h = x * 0x1f123bb5 ^ y * 0x5bd1e995;
  h = (h ^ h >> 15 & 0x1ffff) * 0x2c1b3c6d & 0xffffffff;
  h = (h ^ h >> 12) * 0x297a2d39 & 0xffffffff;
  return h ^ h >> 15;
}

/// Turns colours into escapes for one colour depth.
final class SpacePalette {
  SpacePalette._(this.depth, this.transparent) {
    if (transparent) _grounds[code(SpaceCanvas.night)] = Ansi.bgDefault;
  }

  static final Map<(ColorDepth, bool), SpacePalette> _shared = {};
  factory SpacePalette.of(ColorDepth depth, {bool transparent = false}) =>
      _shared[(depth, transparent)] ??= SpacePalette._(depth, transparent);

  final ColorDepth depth;
  final bool transparent;

  /// Soft light needs a background to fade into. The 256-colour palette has
  /// no dark tints for it, and a transparent page has an unknown one.
  bool get glows => depth == ColorDepth.truecolor && !transparent;
  final Map<int, String> _inks = {}, _grounds = {};

  /// What the terminal can show for [color]; equal codes need no new escape.
  int code(int color) => depth == ColorDepth.truecolor
      ? color
      : _indexed[color >> 9 & 0x7c00 | color >> 6 & 0x3e0 | color >> 3 & 0x1f];

  String ink(int code) => _inks[code] ??= depth == ColorDepth.truecolor
      ? Ansi.fgRgb(code >> 16, code >> 8 & 255, code & 255)
      : Ansi.fg256(code);

  String ground(int code) => _grounds[code] ??= depth == ColorDepth.truecolor
      ? '\x1b[48;2;${code >> 16};${code >> 8 & 255};${code & 255}m'
      : '\x1b[48;5;${code}m';

  /// Whether code [a] can stand in for [b] without a visible step.
  bool near(int a, int b, int tolerance) =>
      a == b || depth == ColorDepth.truecolor && _close(a, b, tolerance);

  // Plain nearest-colour matching turns every dim tint grey, so a wrong hue
  // costs more here than a wrong brightness.
  static final Uint8List _indexed = Uint8List.fromList([
    for (int i = 0; i < 1 << 15; i++)
      _nearest(
        (i >> 10) * 255 / 31,
        (i >> 5 & 31) * 255 / 31,
        (i & 31) * 255 / 31,
      ),
  ]);

  static int _nearest(double r, double g, double b) {
    int best = 16;
    double least = double.infinity;
    for (int i = 16; i < 256; i++) {
      final int color = indexedColor(i);
      final double dr = (color >> 16) - r;
      final double dg = (color >> 8 & 255) - g;
      final double db = (color & 255) - b;
      final double light = 0.3 * dr + 0.59 * dg + 0.11 * db;
      final double hue =
          (dr - light) * (dr - light) +
          (dg - light) * (dg - light) +
          (db - light) * (db - light);
      final double distance = 3 * light * light + hue;
      if (distance < least) {
        least = distance;
        best = i;
      }
    }
    return best;
  }
}

/// Light collected on a 2x4 grid of dots per terminal cell.
final class SpaceCanvas {
  SpaceCanvas(this.columns, this.rows)
    : width = columns * 2,
      height = rows * 4,
      _dots = Uint8List(columns * rows),
      _limits = Uint8List(columns * rows),
      _red = Int32List(columns * rows),
      _green = Int32List(columns * rows),
      _blue = Int32List(columns * rows),
      _glyphs = Uint16List(columns * rows),
      _inks = Int32List(columns * rows),
      grounds = Int32List(columns * rows);

  /// The dashboard's own background, which a cell without light keeps.
  static const int night = 0x040609;
  static const int _blank = 0x20, _upperHalf = 0x2580, _lowerHalf = 0x2584;
  static const int softLimit = 196;

  /// Shading darker than this turns grey in the 256-colour palette.
  static const int _faint = 760;

  /// Light dimmer than this would be a dark patch on a transparent page.
  static const int _patch = 380;
  static const List<int> _bits = [1, 8, 2, 16, 4, 32, 64, 128];

  final int columns, rows, width, height;
  final Uint8List _dots, _limits;
  final Int32List _red, _green, _blue, _inks;
  final Uint16List _glyphs;

  /// Background of each cell, [night] when nothing glows there.
  final Int32List grounds;

  void clear() {
    final int size = columns * rows;
    _dots.fillRange(0, size, 0);
    _limits.fillRange(0, size, softLimit);
    _red.fillRange(0, size, 0);
    _green.fillRange(0, size, 0);
    _blue.fillRange(0, size, 0);
    _glyphs.fillRange(0, size, 0);
    _inks.fillRange(0, size, 0);
    grounds.fillRange(0, size, night);
  }

  /// Adds one dot. Light in a shared cell adds up to at most [limit].
  void light(int x, int y, int color, [int limit = softLimit]) {
    if (x < 0 || y < 0 || x >= width || y >= height) return;
    final int cell = (y >> 2) * columns + (x >> 1);
    _dots[cell] |= _bits[(y & 3) << 1 | (x & 1)];
    _red[cell] += color >> 16;
    _green[cell] += color >> 8 & 255;
    _blue[cell] += color & 255;
    if (limit > _limits[cell]) _limits[cell] = limit;
  }

  /// Adds dots to [cell] in one colour however many there are, for shapes that
  /// show brightness by density.
  void stipple(int cell, int dots, int color) {
    _dots[cell] |= dots;
    _inks[cell] = color;
  }

  /// Adds one dot of a passing event, which colours the whole cell when it is
  /// the brightest thing in it.
  void spark(int x, int y, int color) {
    if (x < 0 || y < 0 || x >= width || y >= height) return;
    final int cell = (y >> 2) * columns + (x >> 1);
    _dots[cell] |= bitAt(x, y);
    if (brightnessOf(color) <= brightnessOf(lightAt(cell))) return;
    _red[cell] = _green[cell] = _blue[cell] = 0;
    _inks[cell] = color;
  }

  static int bitAt(int x, int y) => _bits[(y & 3) << 1 | (x & 1)];

  /// Puts a character in a cell, over any dots.
  void glyph(int column, int row, int character, int color) {
    if (column < 0 || row < 0 || column >= columns || row >= rows) return;
    final int cell = row * columns + column;
    // The background of a half cell belongs to the shape the character covers.
    if (_glyphs[cell] == _upperHalf) grounds[cell] = night;
    _glyphs[cell] = character;
    _inks[cell] = color;
  }

  /// Paints a half cell, for shapes that need shading more than detail.
  void half(int column, int halfRow, int color, double cover) {
    if (column < 0 || halfRow < 0 || column >= columns || halfRow >= rows * 2) {
      return;
    }
    final int cell = (halfRow >> 1) * columns + column;
    if (_glyphs[cell] != _upperHalf) {
      _glyphs[cell] = _upperHalf;
      _inks[cell] = grounds[cell];
    }
    final Int32List side = halfRow.isEven ? _inks : grounds;
    side[cell] = blend(side[cell], color, cover);
  }

  // How far a colour may be off by dot pattern: the fewer dots, the less the
  // eye can tell.
  static final Uint8List _slack = Uint8List.fromList([
    for (int dots = 0; dots < 256; dots++)
      switch ([
        for (int bit = 0; bit < 8; bit++) dots >> bit & 1,
      ].reduce((a, b) => a + b)) {
        <= 2 => 44,
        <= 4 => 32,
        _ => 24,
      },
  ]);

  // Dense dust approaches its limit instead of clipping at it.
  static final List<Float32List> _exposure = [
    for (int limit = 0; limit < 256; limit++) Float32List(0),
  ];
  static Float32List _curve(int limit) {
    final Float32List known = _exposure[limit];
    if (known.isNotEmpty) return known;
    return _exposure[limit] = Float32List.fromList([
      for (int i = 0; i < 1024; i++)
        i == 0 ? 0 : limit * (1 - math.exp(-i / limit)) / i,
    ]);
  }

  int dotsAt(int cell) => _glyphs[cell] == 0 ? _dots[cell] : 0;

  /// What shines in [cell] apart from its dots.
  int glowAt(int cell) => _glyphs[cell] == _upperHalf
      ? blend(_inks[cell], grounds[cell], 0.5)
      : grounds[cell];

  int lightAt(int cell) {
    final int r = _red[cell], g = _green[cell], b = _blue[cell];
    final int most = math.max(r, math.max(g, b));
    final double scale =
        _curve(_limits[cell])[math.min(most, 1023)] *
        (most > 1023 ? 1023 / most : 1);
    // Dots shine on top of the glow behind them, never as holes in it.
    final int ink = _inks[cell], behind = grounds[cell];
    int sum(double light, int shift) => math.min(
      255,
      light.toInt() + (ink >> shift & 255) + (behind >> shift & 255),
    );
    return rgb(sum(r * scale, 16), sum(g * scale, 8), sum(b * scale, 0));
  }

  /// Writes the cells of [row] from [start] up to [end]. Neighbours close in
  /// colour share an escape, since escapes are most of what a frame sends.
  void write(
    StringBuffer out,
    int row,
    int start,
    int end,
    SpacePalette palette,
  ) {
    final int plain = palette.code(night);
    final int least = palette.depth == ColorDepth.truecolor ? _patch : _faint;
    int ink = -1, ground = plain;
    final int first = row * columns;
    for (int cell = first + start; cell < first + end; cell++) {
      final int dots = _dots[cell];
      int glyph = _glyphs[cell], front = _inks[cell], back = grounds[cell];
      int inkSlack = 6, groundSlack = 3;
      if (glyph == _upperHalf && !palette.glows) {
        if (brightnessOf(front) < least) front = night;
        if (brightnessOf(back) < least) back = night;
        // Too faint for a shape of its own, so its stars show instead.
        if (front == night && back == night) glyph = 0;
      }
      if (glyph == _upperHalf) {
        // Fonts often leave a sliver of background beside a half block, which
        // shows least when the background is the darker half.
        if (brightnessOf(front) < brightnessOf(back)) {
          glyph = _lowerHalf;
          (front, back) = (back, front);
        }
        if (_close(front, back, 5)) glyph = _blank;
      } else {
        if (!palette.glows) back = night;
        if (glyph == 0 && dots == 0) {
          glyph = _blank;
        } else if (glyph == 0) {
          glyph = 0x2800 + dots;
          front = lightAt(cell) & 0xfcfcfc;
          inkSlack = _slack[dots];
          groundSlack = 4;
          if (palette.transparent && brightnessOf(front) < _patch) {
            glyph = _blank;
          }
        }
      }
      final int behind = back == night ? plain : palette.code(back);
      if (behind != ground &&
          (behind == plain || !palette.near(ground, behind, groundSlack))) {
        ground = behind;
        out.write(palette.ground(ground));
      }
      if (glyph != _blank) {
        final int color = palette.code(front);
        if (ink < 0 || !palette.near(ink, color, inkSlack)) {
          ink = color;
          out.write(palette.ink(ink));
        }
      }
      out.writeCharCode(glyph);
    }
    if (ground != plain) out.write(palette.ground(plain));
  }
}
