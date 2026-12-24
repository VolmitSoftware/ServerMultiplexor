import 'dart:math' as math;
import 'dart:typed_data';

import 'canvas.dart';

/// The background that [red], [green] and [blue] light gives, never brighter
/// than text can stand: the dimmest tones the dashboard writes in keep a
/// contrast of 4.5:1 on it.
int shade(double red, double green, double blue) {
  final double most = math.max(red, math.max(green, blue));
  if (most < 0.5) return SpaceCanvas.night;
  // Dark colours lose their hue first, and pale light would leave plain grey.
  final double least = math.max(0, math.min(red, math.min(green, blue)));
  final double depth = 2 + 2.5 * least / most;
  double deep(double value) =>
      most * math.pow(math.max(0, value) / most, depth);
  // A dark yellow is olive; a dim warm light should look like embers.
  double share(double value) => (value / most * 7).clamp(0, 1);
  final double ember = red < most
      ? 0
      : share(green - blue) * share(red - green);
  double warm(double value, double part) =>
      value + (red * part - value) * ember;
  final double r = deep(red);
  final double g = warm(deep(green), 0.22), b = warm(deep(blue), 0.06);
  final double level = math.sqrt(
    0.2126 * r * r + 0.7152 * g * g + 0.0722 * b * b,
  );
  final double scale =
      _brightest * (1 - math.exp(-level * 1.6 / _brightest)) / level;
  return rgb(
    4 + (r * scale).round(),
    6 + (g * scale).round(),
    9 + (b * scale).round(),
  );
}

const double _brightest = 19.4;

/// One moment of a scene seen from behind text: its dots, dimmed, and its glow
/// as a background for every cell.
final class Plate {
  Plate(int cells)
    : dots = Uint8List(cells),
      inks = Int32List(cells),
      tints = Int32List(cells);

  int _tick = -1;
  Object? _subject;
  SpacePalette? _palette;
  final Uint8List dots;
  final Int32List inks, tints;
}

/// Turns the painted canvas into a plate and keeps it until the scene moves.
final class Backdrop {
  Backdrop(this.canvas)
    : _red = Float32List(canvas.columns * canvas.rows),
      _green = Float32List(canvas.columns * canvas.rows),
      _blue = Float32List(canvas.columns * canvas.rows);

  final SpaceCanvas canvas;
  final Float32List _red, _green, _blue;
  late final Float32List _line = Float32List(
    math.max(canvas.columns, canvas.rows),
  );
  late final Plate _plate = Plate(canvas.columns * canvas.rows);

  /// The plate of [subject] at [tick], painted now unless it is still around.
  Plate at(
    int tick,
    Object subject,
    SpacePalette palette,
    void Function() paint,
  ) {
    if (_plate._tick == tick &&
        identical(_plate._subject, subject) &&
        identical(_plate._palette, palette)) {
      return _plate;
    }
    canvas.clear();
    paint();
    if (palette.transparent) {
      _sift(_plate);
    } else {
      _develop(_plate);
    }
    _plate
      .._tick = tick
      .._subject = subject
      .._palette = palette;
    return _plate;
  }

  /// Keeps only dots that stand out from any dark terminal background: a
  /// dimmer one would look like dirt on it.
  void _sift(Plate plate) {
    for (int cell = 0; cell < plate.dots.length; cell++) {
      final int dots = canvas.dotsAt(cell);
      plate.dots[cell] = 0;
      if (dots == 0) continue;
      final int ink = dimmed(canvas.lightAt(cell), 0.72 - 0.05 * _count[dots]);
      if (brightnessOf(ink) < _dimmest) continue;
      plate.dots[cell] = dots;
      plate.inks[cell] = ink;
    }
  }

  static const int _dimmest = 560;

  void _develop(Plate plate) {
    final int cells = canvas.columns * canvas.rows;
    for (int cell = 0; cell < cells; cell++) {
      final int glow = canvas.glowAt(cell);
      final int dots = plate.dots[cell] = canvas.dotsAt(cell);
      double red = ((glow >> 16) - 4).toDouble();
      double green = ((glow >> 8 & 255) - 6).toDouble();
      double blue = ((glow & 255) - 9).toDouble();
      if (dots != 0) {
        final int light = canvas.lightAt(cell);
        plate.inks[cell] = dimmed(light, 0.58 - 0.045 * _count[dots]);
        final double share = _count[dots] * 0.05;
        red += (light >> 16) * share;
        green += (light >> 8 & 255) * share;
        blue += (light & 255) * share;
      }
      _red[cell] = red;
      _green[cell] = green;
      _blue[cell] = blue;
    }
    for (final Float32List field in [_red, _green, _blue]) {
      _soften(field);
    }
    for (int cell = 0; cell < cells; cell++) {
      plate.tints[cell] = shade(_red[cell], _green[cell], _blue[cell]);
    }
  }

  static final Uint8List _count = Uint8List.fromList([
    for (int dots = 0; dots < 256; dots++)
      [
        for (int bit = 0; bit < 8; bit++) dots >> bit & 1,
      ].fold(0, (int sum, int bit) => sum + bit),
  ]);

  /// Spreads light over its neighbours, as far down as across: a cell is
  /// twice as high as it is wide.
  void _soften(Float32List field) {
    for (int pass = 0; pass < 2; pass++) {
      for (int row = 0; row < canvas.rows; row++) {
        _spread(field, row * canvas.columns, 1, canvas.columns, 3);
      }
      for (int column = 0; column < canvas.columns; column++) {
        _spread(field, column, canvas.columns, canvas.rows, 1);
      }
    }
  }

  void _spread(Float32List field, int start, int step, int length, int reach) {
    double sum = 0;
    for (int i = 0; i < length; i++) {
      _line[i] = field[start + i * step];
      if (i < reach) sum += _line[i];
    }
    final double share = 1 / (2 * reach + 1);
    for (int i = 0; i < length; i++) {
      if (i + reach < length) sum += _line[i + reach];
      if (i > reach) sum -= _line[i - reach - 1];
      field[start + i * step] = sum * share;
    }
  }
}

/// The dots of passing events across the window, and the glow around them.
final class Sparks {
  Sparks(this._columns, this._rows)
    : dots = Uint8List(_columns * _rows),
      inks = Int32List(_columns * _rows),
      _halo = Float32List(_columns * _rows),
      _hues = Int32List(_columns * _rows),
      _reached = Uint8List(_rows);

  final int _columns, _rows;
  final Uint8List dots, _reached;
  final Int32List inks, _hues;
  final Float32List _halo;

  bool reaches(int row) => _reached[row] != 0;

  void add(int x, int y, int color) {
    final int column = x >> 1, row = y >> 2;
    if (column < 0 || row < 0 || column >= _columns || row >= _rows) return;
    final int cell = row * _columns + column;
    dots[cell] |= SpaceCanvas.bitAt(x, y);
    final double level = brightnessOf(color) / 2550;
    if (level >= brightnessOf(inks[cell]) / 2550) inks[cell] = color;
    for (int dy = -1; dy <= 1; dy++) {
      if (row + dy < 0 || row + dy >= _rows) continue;
      _reached[row + dy] = 1;
      for (int dx = -4; dx <= 4; dx++) {
        if (column + dx < 0 || column + dx >= _columns) continue;
        final int near = cell + dy * _columns + dx;
        final double halo =
            level * (1 - dx.abs() / 5) * (dy == 0 ? 1 : 0.5) * 1.4;
        if (halo <= _halo[near]) continue;
        _halo[near] = halo;
        _hues[near] = color;
      }
    }
  }

  int over(int tint, int cell) {
    final double halo = _halo[cell];
    if (halo == 0) return tint;
    final int hue = _hues[cell];
    return blend(
      tint,
      shade(
        (hue >> 16).toDouble(),
        (hue >> 8 & 255).toDouble(),
        (hue & 255).toDouble(),
      ),
      math.min(1, halo),
    );
  }
}
