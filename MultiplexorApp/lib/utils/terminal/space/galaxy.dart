import 'dart:math' as math;
import 'dart:typed_data';

import 'canvas.dart';
import 'sky.dart';

/// A tilted barred spiral. The arms are a wave that turns on its own while
/// the stars overtake it, inner ones faster, so the arms never wind up.
final class Galaxy {
  /// Reaches [share] of the canvas width to either side, with [density] stars
  /// per dot of disk.
  Galaxy(
    SpaceCanvas canvas,
    this._sky, {
    required double share,
    required double density,
  }) {
    final double w = canvas.width.toDouble(), h = canvas.height.toDouble();
    _radius = math.min(w * share, h * 1.9);
    _squash = (h * 0.47 / _radius).clamp(0.24, 0.52);
    final double lean = -0.21 * math.min(1, h / w * 2.4);
    _xx = math.cos(lean);
    _xy = math.sin(lean);
    _cx = w / 2;
    _cy = h / 2;
    _seed(density);
    _shade(canvas);
  }

  static const int _wave = 4096 * 256 ~/ 1500;
  final Sky _sky;
  late final double _radius, _squash, _xx, _xy, _cx, _cy;

  late final Float32List _distance, _lift;
  late final Int32List _start, _speed, _crest, _color;
  late final Uint8List _need;
  final List<({double r, int angle, int color, double lift})> _knots = [];

  late final Uint16List _cellCrest;
  late final Float32List _cellDisk, _cellBulge;
  final List<({int column, int half, int color})> _core = [];

  /// Where the arm crest lies at [r], as a share of the disk radius.
  static double _arm(double r) =>
      -3.1 * math.log(r + 0.03) + 0.13 * math.sin(9 * r + 1);

  /// Brightness around the wave: two main arms, two faint ones between, and a
  /// dust lane cut into the inner edge of each main arm.
  static final Float32List _profile = Float32List.fromList([
    for (int i = 0; i < Turn.steps; i++)
      _wavefront(i * 2 * math.pi / Turn.steps),
  ]);

  static final Float32List _haze = Float32List.fromList([
    for (int i = 0; i < Turn.steps; i++)
      0.1 +
          _hill(i * 2 * math.pi / Turn.steps, 0, 0.5) +
          _hill(i * 2 * math.pi / Turn.steps, math.pi, 0.5),
  ]);

  static double _hill(double angle, double at, double width) {
    double d = (angle - at) % (2 * math.pi);
    if (d > math.pi) d -= 2 * math.pi;
    return math.exp(-d * d / (2 * width * width));
  }

  static double _wavefront(double angle) {
    double hill(double at, double width) => _hill(angle, at, width);
    final double arms =
        0.07 +
        hill(0, 0.27) +
        0.95 * hill(math.pi, 0.27) +
        0.30 * hill(1.55, 0.2) +
        0.26 * hill(1.55 + math.pi, 0.2);
    final double lanes = hill(0.42, 0.1) + hill(math.pi + 0.42, 0.1);
    return arms * (1 - 0.88 * math.min(1, lanes));
  }

  void _seed(double density) {
    final math.Random random = math.Random(731);
    double spread() =>
        random.nextDouble() + random.nextDouble() + random.nextDouble() - 1.5;
    final int disk = (_radius * _radius * _squash * math.pi * density).round();
    final int bulge = disk ~/ 7;
    final int count = disk + bulge;
    _distance = Float32List(count);
    _lift = Float32List(count);
    _start = Int32List(count);
    _speed = Int32List(count);
    _crest = Int32List(count);
    _color = Int32List(count);
    _need = Uint8List(count);
    for (int i = 0; i < count; i++) {
      final bool old = i >= disk;
      final double r = old
          ? 0.17 * spread().abs() * 1.25
          : 0.05 + 0.95 * math.pow(random.nextDouble(), 0.6);
      final double angle = random.nextDouble() * 2 * math.pi;
      _distance[i] = r * _radius;
      _lift[i] = spread() * _radius * (old ? 0.06 * (1 - r) : 0.012);
      _start[i] = Turn.of(angle);
      _speed[i] = (Turn.steps * 256 / (330 + 1500 * r)).round();
      _crest[i] = Turn.of(angle - _arm(r));
      final double heat = random.nextDouble();
      if (old) {
        _need[i] = 0;
        _color[i] = dimmed(blend(0xffd9a0, 0xff9a58, r * 4 + heat * 0.3), 0.55);
      } else {
        // The rim fades out star by star instead of ending at an edge.
        final double fade = ((1 - r) / 0.4).clamp(0, 1);
        final double need = random.nextDouble();
        if (i % 6 == 0) {
          _need[i] = need > fade * fade ? 255 : 1;
          _color[i] = dimmed(blend(0xffc890, 0x9a86a8, r * 1.5), 0.3);
          continue;
        }
        _need[i] = need > fade ? 255 : (24 + 190 * need).round();
        _color[i] = blend(
          0xffbf8a,
          heat > 0.9
              ? 0xf0f5ff
              : blend(0x9cc4ff, 0x6484f5, r * 0.8 + heat * 0.3),
          (r - 0.1) * 5,
        );
      }
    }
    for (int i = 0; i < 26; i++) {
      final double r = 0.2 + 0.68 * random.nextDouble();
      final double angle =
          _arm(r) + (i.isEven ? 0 : math.pi) + 0.16 * spread() - 0.08;
      final int color = i % 5 == 0 ? 0xc04cff : 0xff3f86;
      final int dots = 7 + random.nextInt(9);
      for (int j = 0; j < dots; j++) {
        _knots.add((
          r: r * _radius + spread() * 1.7,
          angle: Turn.of(angle + spread() * 1.9 / (r * _radius)),
          color: color,
          lift: spread(),
        ));
      }
    }
  }

  void _shade(SpaceCanvas canvas) {
    final int size = canvas.columns * canvas.rows;
    _cellCrest = Uint16List(size);
    _cellDisk = Float32List(size);
    _cellBulge = Float32List(size);
    for (int cell = 0; cell < size; cell++) {
      final double dx = (cell % canvas.columns) * 2 + 1 - _cx;
      final double dy = (cell ~/ canvas.columns) * 4 + 2 - _cy;
      final double along = dx * _xx + dy * _xy;
      final double across = (dy * _xx - dx * _xy) / _squash;
      final double r = math.sqrt(along * along + across * across) / _radius;
      _cellCrest[cell] = Turn.of(math.atan2(across, along) - _arm(r));
      _cellDisk[cell] = r >= 1 ? 0 : math.pow(1 - r, 1.1) * math.min(1, r * 4);
      _cellBulge[cell] = _bulge(dx, dy);
      if (_cellBulge[cell] < 0.3) continue;
      for (int side = 0; side < 2; side++) {
        final double glow = _bulge(dx, dy - 1 + 2 * side);
        _core.add((
          column: cell % canvas.columns,
          half: cell ~/ canvas.columns * 2 + side,
          color: _glow(0, glow),
        ));
      }
    }
  }

  /// Light of the round centre at an offset from it, in dots.
  double _bulge(double dx, double dy) {
    final double u = (dx * _xx + dy * _xy) / _radius;
    final double v = (dy * _xx - dx * _xy) / _radius / 0.62;
    final double d = u * u + v * v;
    return 0.66 * math.exp(-d * 1100) +
        0.4 * math.exp(-d * 190) +
        0.13 * math.exp(-d * 28);
  }

  static int _glow(double arm, double bulge) => rgb(
    math.min(4 + arm * 11 + bulge * 226, 255).toInt(),
    math.min(6 + arm * 15 + bulge * 158 + bulge * bulge * 40, 236).toInt(),
    math.min(9 + arm * 34 + bulge * 84 + bulge * bulge * 80, 204).toInt(),
  );

  void paint(SpaceCanvas canvas, int tick) {
    _sky.paint(canvas, tick);
    final int wave = _wave * tick >> 8;
    final Int32List grounds = canvas.grounds;
    for (int cell = 0; cell < grounds.length; cell++) {
      final double disk = _cellDisk[cell];
      if (disk == 0) continue;
      grounds[cell] = _glow(
        disk * _haze[(_cellCrest[cell] - wave) & Turn.mask],
        _cellBulge[cell],
      );
    }
    final Float32List sin = Turn.sin, cos = Turn.cos;
    for (int i = 0; i < _distance.length; i++) {
      final int turned = _speed[i] * tick >> 8;
      final int need = _need[i];
      double gain = 1;
      if (need > 0) {
        final double density =
            _profile[(_crest[i] + turned - wave) & Turn.mask] * 255;
        if (density < need) continue;
        gain = need == 1
            ? 1
            : 0.34 + 0.66 * math.min(1, (density - need) / 150);
      }
      final int angle = _start[i] + turned & Turn.mask;
      final double along = _distance[i] * cos[angle];
      final double across = _distance[i] * sin[angle] * _squash + _lift[i];
      final int color = _color[i];
      canvas.light(
        (_cx + along * _xx - across * _xy).toInt(),
        (_cy + along * _xy + across * _xx).toInt(),
        rgb(
          ((color >> 16) * gain).toInt(),
          ((color >> 8 & 255) * gain).toInt(),
          ((color & 255) * gain).toInt(),
        ),
      );
    }
    for (final cell in _core) {
      canvas.half(cell.column, cell.half, cell.color, 1);
    }
    for (final knot in _knots) {
      final int angle = knot.angle + wave & Turn.mask;
      final double along = knot.r * cos[angle];
      final double across = knot.r * sin[angle] * _squash + knot.lift;
      canvas.light(
        (_cx + along * _xx - across * _xy).toInt(),
        (_cy + along * _xy + across * _xx).toInt(),
        knot.color,
        225,
      );
    }
  }
}
