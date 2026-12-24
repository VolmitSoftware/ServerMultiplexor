import 'dart:math' as math;
import 'dart:typed_data';

import 'canvas.dart';
import 'sky.dart';

typedef _Star = ({double x, double y, double start, double pace, int tint});

/// Flight down a corridor of gas toward a distant light. The heading wanders
/// and the view rolls, both too slowly to notice except when looking back.
final class Warp {
  Warp(SpaceCanvas canvas) {
    _wide = canvas.width / 2;
    _tall = canvas.height / 2;
    _reach = math.sqrt(_wide * _wide + _tall * _tall);
    _mapWidth = canvas.columns * 2 + 1;
    _mapHeight = canvas.rows * 2 + 1;
    _corridor = Int32List(_mapWidth * _mapHeight);
    _nearness = Uint8List(_mapWidth * _mapHeight);
    _vignette = Uint16List(canvas.columns * canvas.rows);
    _mapCorridor(canvas);
    final math.Random random = math.Random(4177);
    double side() => random.nextDouble() * 2 - 1;
    // A small window needs a denser field to read as one.
    final int count = 90 + canvas.columns * canvas.rows ~/ 10;
    for (int i = 0; i < count; i++) {
      _stars.add((
        x: side() * _wide * 0.95,
        y: side() * _tall * 1.35,
        start: random.nextDouble(),
        pace: 0.004 + 0.0022 * random.nextDouble(),
        tint: random.nextInt(temperatures.length),
      ));
    }
  }

  late final double _wide, _tall, _reach;
  late final int _mapWidth, _mapHeight;
  late final Int32List _corridor;
  late final Uint8List _nearness;
  late final Uint16List _vignette;
  final List<_Star> _stars = [];

  // Gas around the corridor: one lap across, depth down, both seamless.
  static const int _lap = 256, _deep = 128;
  static final Int32List _gas = _makeGas();

  static Int32List _makeGas() {
    final math.Random random = math.Random(58);
    Float32List field(int across, int down) {
      final List<double> knots = [
        for (int i = 0; i < across * down; i++) random.nextDouble(),
      ];
      final Float32List out = Float32List(_lap * _deep);
      double ease(double t) => t * t * (3 - 2 * t);
      for (int y = 0; y < _deep; y++) {
        for (int x = 0; x < _lap; x++) {
          final double u = x * across / _lap, v = y * down / _deep;
          final int i = u.floor(), j = v.floor();
          final double s = ease(u - i), t = ease(v - j);
          double knot(int a, int b) => knots[b % down * across + a % across];
          out[y * _lap + x] =
              (knot(i, j) * (1 - s) + knot(i + 1, j) * s) * (1 - t) +
              (knot(i, j + 1) * (1 - s) + knot(i + 1, j + 1) * s) * t;
        }
      }
      return out;
    }

    double ridge(double value) => 1 - (2 * value - 1).abs();
    final Float32List broad = field(5, 3), hue = field(4, 2);
    final Float32List folds = field(13, 5), threads = field(37, 9);
    return Int32List.fromList([
      for (int i = 0; i < _lap * _deep; i++)
        _tint(
          hue[i],
          ((broad[i] - 0.3) * 2.2).clamp(0, 1) *
              (0.2 +
                  0.8 * math.pow(ridge(folds[i]), 2.4) +
                  0.45 * math.pow(ridge(threads[i]), 3)),
        ),
    ]);
  }

  // A few steps of brightness look the same as many and cost fewer escapes.
  static int _tint(double hue, double level) => dimmed(
    hue < 0.45
        ? blend(0x0f5a66, 0x22409a, hue / 0.45)
        : blend(0x22409a, 0x8a2466, (hue - 0.45) * 2.2),
    (level * 14).round() / 14,
  );

  void paint(SpaceCanvas canvas, int tick) {
    final double cx = _wide * (1 + 0.2 * math.sin(tick / 410 + 0.4));
    final double cy = _tall * (1 + 0.2 * math.sin(tick / 290 + 1));
    final double roll = 0.4 * math.sin(tick / 530);
    _paintGas(canvas, cx, cy, roll, tick);
    _paintStars(canvas, cx, cy, roll, tick);
    _paintLight(canvas, cx, cy, tick);
  }

  /// Precomputes direction and depth around the vanishing point, for every
  /// offset a cell can have from it.
  void _mapCorridor(SpaceCanvas canvas) {
    for (int y = 0; y < _mapHeight; y++) {
      final double dy = (y - canvas.rows) * 4;
      for (int x = 0; x < _mapWidth; x++) {
        final double dx = (x - canvas.columns) * 2;
        final double far = math.sqrt(dx * dx + dy * dy) / _reach;
        // A step in depth covers more screen the closer it is, hence the log.
        final int depth = (math.log(far + 0.02) * 34).floor() & _deep - 1;
        final int lap = (math.atan2(dy, dx) * _lap / (2 * math.pi)).floor();
        _corridor[y * _mapWidth + x] = depth * _lap + (lap & _lap - 1);
        _nearness[y * _mapWidth + x] = (math.min(1, far * 3.4) * 160).round();
      }
    }
    for (int row = 0; row < canvas.rows; row++) {
      final int ends = math.min(row, canvas.rows - 1 - row) + 1;
      for (int column = 0; column < canvas.columns; column++) {
        final int sides = math.min(column, canvas.columns - 1 - column) + 1;
        _vignette[row * canvas.columns + column] =
            (math.min(1, ends / 5) * math.min(1, sides / 14) * 256).round();
      }
    }
  }

  void _paintGas(
    SpaceCanvas canvas,
    double cx,
    double cy,
    double roll,
    int tick,
  ) {
    final int left = canvas.columns - cx ~/ 2, top = canvas.rows - cy ~/ 4;
    final int depth = (-tick * 0.3).floor() * _lap;
    final int lap = (-roll * _lap / (2 * math.pi)).floor();
    int cell = 0;
    for (int row = 0; row < canvas.rows; row++) {
      int at = (row + top) * _mapWidth + left;
      for (int column = 0; column < canvas.columns; column++, at++, cell++) {
        final int place = _corridor[at];
        final int gas =
            _gas[(place + depth & _gas.length - _lap) |
                (place + lap & _lap - 1)];
        if (gas == 0) continue;
        final int level = _nearness[at] * _vignette[cell] >> 8;
        canvas.grounds[cell] = rgb(
          4 + ((gas >> 16) * level >> 8),
          6 + ((gas >> 8 & 255) * level >> 8),
          9 + ((gas & 255) * level >> 8),
        );
      }
    }
  }

  // Streak colours by star temperature, distance out, brightness and place
  // along the streak.
  static const int _outs = 6, _levels = 8, _parts = 6;
  static final Int32List _streak = Int32List.fromList([
    for (int tint = 0; tint < temperatures.length; tint++)
      for (int out = 0; out < _outs; out++)
        for (int level = 1; level <= _levels; level++)
          for (int part = 0; part < _parts; part++)
            _streakColor(
              temperatures[tint],
              out / (_outs - 1),
              level / _levels,
              (part + 0.5) / _parts,
            ),
  ]);

  static int _streakColor(int star, double far, double level, double along) {
    final int lead = blend(star, 0x9fdcff, far * 0.8);
    final int wake = blend(0x5b8dff, 0x8f4bff, far * 1.2);
    return dimmed(
      blend(wake, lead, along * along),
      level * (0.14 + 0.86 * along),
    );
  }

  void _paintStars(
    SpaceCanvas canvas,
    double cx,
    double cy,
    double roll,
    int tick,
  ) {
    final double cos = math.cos(roll), sin = math.sin(roll);
    const double scale = 0.42;
    for (final _Star star in _stars) {
      final double depth = 1 - (star.start + star.pace * tick) % 1;
      final double x = (star.x * cos - star.y * sin) * scale;
      final double y = (star.x * sin + star.y * cos) * scale;
      final double trail = depth + 0.02 + 0.09 * (1 - depth);
      final double tx = x / trail, ty = y / trail;
      if ((tx + cx - _wide).abs() > _wide || (ty + cy - _tall).abs() > _tall) {
        continue;
      }
      final double dx = x / depth - tx, dy = y / depth - ty;
      final double far = math.sqrt(tx * tx + ty * ty) / _reach;
      final double level = 0.38 + 1.6 * (1 - depth) * (1 - depth);
      final int ramp =
          ((star.tint * _outs + math.min(_outs - 1, far * _outs).floor()) *
                  _levels +
              math.min(_levels - 1, level * _levels).floor()) *
          _parts;
      final int length = math.max(dx.abs(), dy.abs()).ceil();
      final bool wide = depth < 0.3, flat = dx.abs() > dy.abs();
      for (int i = 0; i <= length; i++) {
        final double along = i / (length + 1);
        final int px = (cx + tx + dx * along).floor();
        final int py = (cy + ty + dy * along).floor();
        if (px < 0 || py < 0 || px >= canvas.width || py >= canvas.height) {
          break;
        }
        final int part = (along * _parts).floor();
        final int color = _streak[ramp + part];
        canvas.light(px, py, color, part > 3 ? 230 : SpaceCanvas.softLimit);
        if (wide && part > 1) {
          canvas.light(flat ? px : px + 1, flat ? py + 1 : py, color);
        }
      }
    }
  }

  void _paintLight(SpaceCanvas canvas, double cx, double cy, int tick) {
    final double size = _tall * 0.3;
    final double breath = 1 + 0.06 * math.sin(tick / 23);
    final int span = (size * 1.6).ceil();
    for (int half = ((cy - size) / 2).floor(); half * 2 < cy + size; half++) {
      final double dy = half * 2 + 1 - cy;
      for (
        int column = ((cx - span) / 2).floor();
        column * 2 < cx + span;
        column++
      ) {
        final double dx = column * 2 + 1 - cx;
        final double d = (dx * dx * 0.42 + dy * dy) / (size * size);
        final double glow =
            (0.95 * math.exp(-d * 60) + 0.3 * math.exp(-d * 7)) * breath;
        if (glow < 0.05) continue;
        canvas.half(
          column,
          half,
          blend(0x3a62d8, 0xf4f8ff, glow * 1.1),
          math.min(1, glow),
        );
      }
    }
  }
}
