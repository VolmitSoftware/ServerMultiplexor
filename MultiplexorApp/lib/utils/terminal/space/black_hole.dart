import 'dart:math' as math;
import 'dart:typed_data';

import 'canvas.dart';
import 'sky.dart';

/// A black hole seen from just above its disk. Light paths are traced once
/// per window size, which is what lifts the far side of the disk into a ring
/// above and below the shadow. Distances are in units of the hole's mass.
final class BlackHole {
  /// Sized to show whole in [room] dots of height.
  BlackHole(this._canvas, double room) {
    final double w = _canvas.width.toDouble(), h = _canvas.height.toDouble();
    _scale = math.min(room / 2 / 10.8, w / 2 / 15);
    _cx = w / 2;
    _cy = h * 0.5;
    _outer = math.min(24, w * 0.49 / _scale);
    _tracePaths();
    _traceDisk();
    _makeGas();
    _placeStars();
  }

  static const double _tilt = 9 * math.pi / 180;
  static const double _roll = -7 * math.pi / 180;
  static const double _inner = 5.2;
  static const double _shadow = 5.196;
  static const int _bends = 320, _turns = 360, _rings = 96;
  static const double _reach = 32;

  final SpaceCanvas _canvas;
  late final double _scale, _cx, _cy, _outer;

  // Distance from the hole along the light path of each impact parameter,
  // for each angle swept since leaving the viewer.
  final Float32List _paths = Float32List(_bends * _turns);

  // The lit dots, each with its place on the disk.
  late final Int32List _cells, _angles;
  late final Uint8List _bits, _ring, _light;
  late final Int32List _inks = Int32List(_canvas.columns * _canvas.rows);
  final List<({int cell, int color})> _haze = [];
  final Int32List _spin = Int32List(_rings + 1);
  final List<Uint8List> _gas = [];
  late final Int32List _places = Int32List(_rings * 256)
    ..fillRange(0, _rings * 256, -1);
  final List<({double x, double y, int seed, double level})> _stars = [];

  void _tracePaths() {
    const double step = 2 * math.pi / _turns;
    for (int i = 0; i < _bends; i++) {
      final double impact = (i + 0.5) * _reach / _bends;
      double u = 0, slope = 1 / impact;
      for (int j = 0; j < _turns; j++) {
        _paths[i * _turns + j] = u > 1e-4 ? 1 / u : 1e4;
        for (int k = 0; k < 4; k++) {
          const double dt = step / 4;
          final double half = slope + (3 * u * u - u) * dt / 2;
          u += half * dt;
          slope = half + (3 * u * u - u) * dt / 2;
          if (u > 0.5 || u < 0) break;
        }
        if (u > 0.5 || u < 0) {
          final double stop = u < 0 ? 1e4 : 0;
          for (int rest = j + 1; rest < _turns; rest++) {
            _paths[i * _turns + rest] = stop;
          }
          break;
        }
      }
    }
  }

  double _distance(double impact, double turn) {
    final int i = (impact * _bends / _reach).floor();
    final double at = turn * _turns / (2 * math.pi);
    final int j = at.floor();
    if (i >= _bends || j + 1 >= _turns) return 1e4;
    final double from = _paths[i * _turns + j], to = _paths[i * _turns + j + 1];
    if (from < 2 || to < 2) return 0;
    return from + (to - from) * (at - j);
  }

  void _traceDisk() {
    final List<int> dots = [],
        rings = [],
        angles = [],
        lights = [],
        colors = [];
    final Float32List glow = Float32List(_canvas.columns * _canvas.rows);
    final double sin = math.sin(_tilt), cos = math.cos(_tilt);
    for (int y = 0; y < _canvas.height; y++) {
      for (int x = 0; x < _canvas.width; x++) {
        final double sx = (x + 0.5 - _cx) / _scale;
        final double sy = (_cy - y - 0.5) / _scale;
        final double dx = sx * math.cos(_roll) - sy * math.sin(_roll);
        final double dy = sx * math.sin(_roll) + sy * math.cos(_roll);
        final double impact = math.sqrt(dx * dx + dy * dy);
        if (impact < 0.5) continue;
        // The path crosses the disk plane where its height is zero.
        double turn = math.atan2(-sin, dy / impact * cos);
        if (turn < 0) turn += math.pi;
        double brightest = 0;
        int ring = 0, angle = 0, color = 0;
        for (int image = 0; image < 2; image++, turn += math.pi) {
          final double r = _distance(impact, turn);
          if (r < 2) break;
          if (r < _inner || r > _outer) continue;
          final double along = r * math.sin(turn) * dx / impact;
          final double near =
              r * (math.cos(turn) * cos - math.sin(turn) * dy / impact * sin);
          // The side turning toward the viewer is brighter and hotter.
          final double shift =
              math.sqrt(1 - 3 / r) / (1 + math.pow(r, -1.5) * dx * cos);
          final double edge =
              math.min(1, (r - _inner) * 1.8 + 0.25) *
              math.min(1, (_outer - r) / (_outer * 0.5));
          final double level =
              1.9 *
              edge *
              math.pow(_inner / r, 1.4) *
              math.pow(shift * 1.2, 1.9);
          if (level <= brightest) continue;
          brightest = level;
          ring = ((r - _inner) / (_outer - _inner) * (_rings - 1)).floor();
          angle = Turn.of(math.atan2(near, along));
          color = _fire(math.pow(_inner / r, 0.7) * shift * 1.25);
        }
        final double rim = 1 - ((impact - _shadow - 0.12) * _scale).abs() / 0.8;
        if (rim > 0 && rim > brightest) {
          brightest = 1.2;
          ring = _rings;
          angle = 0;
          color = _fire(0.95 / (1 + 0.075 * dx));
        }
        if (brightest < 0.012) continue;
        dots.add(y * _canvas.width + x);
        rings.add(ring);
        angles.add(angle);
        lights.add((math.min(brightest, 1.2) * 212).round());
        colors.add(color);
        if (ring == _rings) continue;
        glow[(y >> 2) * _canvas.columns + (x >> 1)] +=
            math.min(brightest, 1.2) / 8;
        _places[ring * 256 + (angle >> 4)] = y * _canvas.width + x;
      }
    }
    _groupByCell(dots, rings, angles, lights, colors);
    _spreadHaze(glow);
  }

  /// Orders the dots by cell and gives each cell one colour, so that moving
  /// gas changes which dots show but not how they are coloured.
  void _groupByCell(
    List<int> dots,
    List<int> rings,
    List<int> angles,
    List<int> lights,
    List<int> colors,
  ) {
    final int width = _canvas.width;
    int cellOf(int dot) =>
        (dot ~/ width >> 2) * _canvas.columns + (dot % width >> 1);
    final List<int> order = [for (int i = 0; i < dots.length; i++) i]
      ..sort((a, b) => cellOf(dots[a]).compareTo(cellOf(dots[b])));
    _cells = Int32List.fromList([for (final int i in order) cellOf(dots[i])]);
    _bits = Uint8List.fromList([
      for (final int i in order)
        SpaceCanvas.bitAt(dots[i] % width, dots[i] ~/ width),
    ]);
    _ring = Uint8List.fromList([for (final int i in order) rings[i]]);
    _angles = Int32List.fromList([for (final int i in order) angles[i]]);
    _light = Uint8List.fromList([for (final int i in order) lights[i]]);
    int first = 0;
    while (first < order.length) {
      int end = first, r = 0, g = 0, b = 0;
      while (end < order.length && _cells[end] == _cells[first]) {
        final int color = colors[order[end++]];
        r += color >> 16;
        g += color >> 8 & 255;
        b += color & 255;
      }
      final int count = end - first;
      _inks[_cells[first]] = dimmed(
        rgb(r ~/ count, g ~/ count, b ~/ count),
        0.78,
      );
      first = end;
    }
  }

  void _spreadHaze(Float32List glow) {
    final int columns = _canvas.columns;
    double at(int x, int y) =>
        x < 0 || y < 0 || x >= columns || y >= _canvas.rows
        ? 0
        : glow[y * columns + x];
    for (int y = 0; y < _canvas.rows; y++) {
      for (int x = 0; x < columns; x++) {
        double sum = 0;
        for (int dx = -3; dx <= 3; dx++) {
          final int weight = 4 - dx.abs();
          sum +=
              weight *
              (2 * at(x + dx, y) + at(x + dx, y - 1) + at(x + dx, y + 1));
        }
        final double amount = sum / 64;
        if (amount > 0.03) {
          _haze.add((
            cell: y * columns + x,
            color: blend(
              SpaceCanvas.night,
              blend(0x561f08, dimmed(_inks[y * columns + x], 0.42), amount),
              amount * amount * 1.1,
            ),
          ));
        }
      }
    }
  }

  /// Glowing gas from dull red through orange to blue-white.
  static int _fire(double heat) {
    const List<int> stops = [
      0x5a1408,
      0xa8330e,
      0xf0711c,
      0xffb45a,
      0xffe6c0,
      0xdfe9ff,
      0xb9d2ff,
    ];
    final double at = (heat * 4.2).clamp(0, stops.length - 1.001);
    return blend(stops[at.floor()], stops[at.floor() + 1], at % 1);
  }

  void _makeGas() {
    final math.Random random = math.Random(97);
    for (int ring = 0; ring < _rings; ring++) {
      final double r = _inner + (_outer - _inner) * ring / (_rings - 1);
      _spin[ring] = (Turn.steps * 256 / (150 * math.pow(r / _inner, 1.5)))
          .round();
      // Streaks are longer than the gas moves between two updates, or the eye
      // would see flicker instead of flow.
      final double perDot = 1024 / (2 * math.pi * r * _scale);
      final Float32List density = Float32List(1024);
      final int clumps = 5 + random.nextInt(5);
      for (int i = 0; i < clumps; i++) {
        final int at = random.nextInt(1024), length = 60 + random.nextInt(220);
        final double weight = 0.4 + 0.6 * random.nextDouble();
        for (int j = 0; j < length; j++) {
          // Dense at the front with a tail that thins out behind it.
          density[(at - j) & 1023] +=
              weight * (1 - j / length) * math.min(1, j / 6);
        }
      }
      // How much light a dot needs to show, in short runs that read as
      // streaks along the orbit.
      final Uint8List needs = Uint8List(1024);
      double grain = 0;
      for (int i = 0, left = 0; i < 1024; i++, left--) {
        if (left <= 0) {
          left = (perDot * (2.5 + 7 * random.nextDouble())).ceil();
          grain = random.nextDouble();
        }
        needs[i] = (255 * math.min(1, grain / (0.45 + density[i]))).round();
      }
      _gas.add(needs);
    }
    _gas.add(Uint8List(1024));
  }

  void _placeStars() {
    final int count = _canvas.width * _canvas.height ~/ 190;
    for (int i = 0; i < count; i++) {
      final int seed = cellHash(i, 7919), place = cellHash(i, 104729);
      _stars.add((
        x: (place & 0xffff) / 0xffff,
        y: (place >> 16 & 0xffff) / 0xffff,
        seed: seed,
        level: 0.18 + 0.4 * math.pow((seed >> 9 & 255) / 255, 2),
      ));
    }
  }

  void paint(SpaceCanvas canvas, int tick) {
    for (final haze in _haze) {
      canvas.grounds[haze.cell] = haze.color;
    }
    _paintStars(canvas, tick);
    int i = 0;
    while (i < _cells.length) {
      final int cell = _cells[i];
      int dots = 0;
      for (; i < _cells.length && _cells[i] == cell; i++) {
        final int ring = _ring[i];
        final int at = _angles[i] + (_spin[ring] * tick >> 8) & Turn.mask;
        if (_light[i] >= _gas[ring][at >> 2]) dots |= _bits[i];
      }
      if (dots != 0) canvas.stipple(cell, dots, _inks[cell]);
    }
    _paintInfall(canvas, tick);
  }

  /// Clumps that lose their orbit and spiral into the hole, one after another.
  void _paintInfall(SpaceCanvas canvas, int tick) {
    for (int i = 0; i < 7; i++) {
      final int cycle = 96 + 13 * i;
      final int now = tick + 41 * i;
      final int start = cellHash(i, now ~/ cycle) & Turn.mask;
      for (int j = 0; j < 22; j++) {
        final double p = now % cycle / cycle - j * 0.0045;
        if (p <= 0) break;
        final double fall = math.pow(p, 2.4).toDouble();
        final int ring = ((1 - fall) * 0.86 * (_rings - 1)).floor();
        final int angle =
            start - (4600 * (p + 2.2 * p * p * p)).floor() & Turn.mask;
        final int dot = _places[ring * 256 + (angle >> 4)];
        if (dot < 0) continue;
        canvas.light(
          dot % canvas.width,
          dot ~/ canvas.width,
          dimmed(
            blend(0xffd9a8, 0xd8e6ff, fall),
            math.min(1, p * 6) * (1 - j / 22),
          ),
          232,
        );
      }
    }
  }

  /// Stars drift past behind the hole and slide around it as they do.
  void _paintStars(SpaceCanvas canvas, int tick) {
    final double w = canvas.width.toDouble(), h = canvas.height.toDouble();
    final double bend = 4 * _shadow * _shadow * 1.1 * _scale * _scale;
    for (final star in _stars) {
      final double x = (star.x + (tick >> 4) / 325) % 1 * w - _cx;
      final double y = star.y * h - _cy;
      final double from = math.sqrt(x * x + y * y) + 0.01;
      final double push = (1 + math.sqrt(1 + bend / (from * from))) / 2;
      canvas.light(
        (_cx + x * push).floor(),
        (_cy + y * push).floor(),
        dimmed(starColor(star.seed), star.level),
      );
    }
  }
}
