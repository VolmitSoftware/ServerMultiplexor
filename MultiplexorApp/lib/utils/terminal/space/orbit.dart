import 'dart:math' as math;
import 'dart:typed_data';

import '../char_width.dart';
import 'canvas.dart';
import 'model.dart';
import 'sky.dart';

/// Where each server was last seen. Frames are rebuilt with every reading, and
/// a new CPU load must change a planet's speed without moving the planet.
final class OrbitMemory {
  final Map<String, _Track> _tracks = {};

  /// Which side of its planet each name is on.
  final Map<String, int> _sides = {};

  _Track _follow(
    String name,
    double radius,
    double pace,
    double phase,
    int tick,
  ) {
    final _Track? known = _tracks[name];
    if (known == null) {
      return _tracks[name] = _Track(phase, pace, tick, radius, radius, tick);
    }
    if (known.pace == pace && known.to == radius) return known;
    return _tracks[name] = _Track(
      known.angleAt(tick),
      pace,
      tick,
      known.radiusAt(tick),
      radius,
      known.to == radius ? known.movedAt : tick,
    );
  }

  void _forgetExcept(Set<String> names) {
    _tracks.removeWhere((name, _) => !names.contains(name));
    _sides.removeWhere((name, _) => !names.contains(name));
  }
}

final class _Track {
  const _Track(
    this.phase,
    this.pace,
    this.since,
    this.from,
    this.to,
    this.movedAt,
  );

  static const int _travel = 24;
  final double phase, pace, from, to;
  final int since, movedAt;

  /// Turns around the sun, 0 to 1.
  double angleAt(int tick) => (phase + pace * (tick - since)) % 1;

  double radiusAt(int tick) {
    // An earlier tick means another dashboard's clock, not a move under way.
    if (tick < movedAt || tick >= movedAt + _travel) return to;
    final double t = (tick - movedAt) / _travel;
    return from + (to - from) * t * t * (3 - 2 * t);
  }
}

typedef _World = ({
  SpaceBody body,
  _Track track,
  int color,
  double size,
  double load,
});

/// The fleet as a small solar system. Running servers are planets, faster and
/// brighter with CPU load and larger with memory; stopped ones are rocks in
/// the outer belt.
final class Orbit {
  Orbit(this._canvas, this._sky, this._bodies, this._memory, this._closed) {
    final double w = _canvas.width.toDouble(), h = _canvas.height.toDouble();
    _cx = w / 2;
    _cy = h / 2;
    _reach = math.max(8, w / 2 - 6);
    _sun = (h * 0.1).clamp(3, 13);
    final double steep = math.min(
      0.55,
      (h / 2 - math.min(7, h * 0.09)) / _reach,
    );
    final double lean = -0.26 * steep;
    _leanCos = math.cos(lean);
    _leanSin = math.sin(lean);
    _squash = math.sqrt(steep * steep - _leanSin * _leanSin) / _leanCos;
    _depth = math.sqrt(1 - _squash * _squash);
  }

  static const double _beltIn = 0.9;
  SpaceCanvas _canvas;
  final Sky _sky;
  final List<SpaceBody> _bodies;
  final OrbitMemory _memory;

  /// Cells the dashboard already uses for its own text, or null to leave out
  /// names and marks.
  final Uint8List? _closed;
  late final double _cx, _cy, _reach, _sun, _squash, _depth, _leanCos, _leanSin;

  List<_World>? _planets, _rocks;
  late final Uint8List _taken = Uint8List(_canvas.columns * _canvas.rows);

  static final RegExp _direct = RegExp(r'38[;:]2[;:](\d+)[;:](\d+)[;:](\d+)');
  static final RegExp _index = RegExp(r'38[;:]5[;:](\d+)');

  /// The colour of a foreground escape, or a neutral blue-grey.
  static int toneColor(String tone) {
    final Match? direct = _direct.firstMatch(tone);
    if (direct != null) {
      return rgb(
        int.parse(direct[1]!) & 255,
        int.parse(direct[2]!) & 255,
        int.parse(direct[3]!) & 255,
      );
    }
    final Match? index = _index.firstMatch(tone);
    return index == null
        ? 0x9fb4c8
        : indexedColor(int.parse(index[1]!).clamp(16, 255));
  }

  void _settle(int tick) {
    final List<SpaceBody> live = [
      for (final SpaceBody body in _bodies)
        if (body.live) body,
    ];
    final List<SpaceBody> idle = [
      for (final SpaceBody body in _bodies)
        if (!body.live) body,
    ];
    _memory._forgetExcept({for (final SpaceBody body in _bodies) body.name});
    final double inner = math.min(0.42, (_sun * 1.7 + 7) / _reach);
    const double outer = _beltIn - 0.06;
    // Orbits closer than this merge where the ring turns away from the viewer.
    final double gap = math.max(5 / _squash, 9) / _reach;
    final int room = math.max(1, (outer - inner) / gap).floor() + 1;
    final int rings = math.min(live.length, room);
    final double lane = rings < 2 ? 1 : (outer - inner) / (rings - 1);
    final double largest = math.min(
      (_canvas.height * 0.085).clamp(2.6, 9),
      math.max(2.4, lane * _reach * _squash * 0.72),
    );
    _planets = [];
    for (int i = 0; i < live.length; i++) {
      final SpaceBody body = live[i];
      final int ring = i % rings;
      final int sharing = (live.length - ring + rings - 1) ~/ rings;
      // Planets that share a ring keep one speed so they never catch up.
      double load = 0;
      for (int j = ring; j < live.length; j += rings) {
        load += live[j].load.clamp(0, 1) / sharing;
      }
      final double radius = rings == 1 ? 0.58 : inner + lane * ring;
      final double phase =
          (ring * 0.381966 + (i ~/ rings) / sharing + 0.09) % 1;
      _planets!.add((
        body: body,
        track: _memory._follow(
          body.name,
          radius,
          0.0011 * (0.3 + 1.7 * load) / math.pow(radius, 1.2),
          phase,
          tick,
        ),
        color: toneColor(body.tone),
        size: largest * (0.42 + 0.58 * math.sqrt(body.size.clamp(0, 1))),
        load: body.load.clamp(0, 1).toDouble(),
      ));
    }
    _rocks = [];
    for (int i = 0; i < idle.length; i++) {
      final double scatter = (cellHash(i, 31) & 1023) / 1023;
      _rocks!.add((
        body: idle[i],
        track: _memory._follow(
          idle[i].name,
          live.isEmpty ? 0.45 + 0.5 * scatter : _beltIn + 0.02 + 0.07 * scatter,
          0.00042,
          (i * 0.618034 + 0.31) % 1,
          tick,
        ),
        color: toneColor(idle[i].tone),
        size: idle[i].focused ? 2.7 : 1.6,
        load: 0,
      ));
    }
  }

  /// How far round [world] is, in steps of half a dot so that a slow planet
  /// leaves its rows alone between moves.
  double _turns(_World world, int tick) {
    final double steps = (world.track.to * _reach * 12.6).ceilToDouble();
    return (world.track.angleAt(tick) * steps).floor() / steps;
  }

  ({double x, double y}) _place(double radius, double turns) {
    final int angle = (turns * Turn.steps).floor() & Turn.mask;
    final double along = radius * _reach * Turn.cos[angle];
    final double across = radius * _reach * Turn.sin[angle] * _squash;
    return (
      x: _cx + along * _leanCos - across * _leanSin,
      y: _cy + along * _leanSin + across * _leanCos,
    );
  }

  void paint(SpaceCanvas canvas, int tick) {
    _canvas = canvas;
    if (_planets == null) _settle(tick);
    final List<_World> planets = _planets!;
    _sky.paint(_canvas, tick);
    _paintSunlight();
    _paintBelt(tick);
    for (final _World planet in planets) {
      _paintPath(planet, tick);
    }
    final Uint8List? closed = _closed;
    if (closed == null) {
      _paintDistant(tick);
      return;
    }
    for (final _World rock in _rocks!) {
      if (!rock.body.focused) _paintRock(rock, tick);
    }
    final List<_World> order = [...planets]
      ..sort((a, b) => _height(a, tick).compareTo(_height(b, tick)));
    bool sunDone = false;
    for (final _World planet in order) {
      if (!sunDone && _height(planet, tick) >= 0) {
        _paintSun(tick);
        sunDone = true;
      }
      _paintPlanet(planet, tick);
    }
    if (!sunDone) _paintSun(tick);
    for (final _World rock in _rocks!) {
      if (rock.body.focused) _paintRock(rock, tick);
    }
    for (final _World world in [...planets, ..._rocks!]) {
      _paintMarks(world, tick);
    }
    _paintNames(tick, closed);
  }

  /// The same system as light alone, for a view with text in front of it.
  void _paintDistant(int tick) {
    _shine(_cx, _cy, _sun * 3.2, 0xf0781c, 0.24);
    for (final _World rock in _rocks!) {
      _paintRock(rock, tick);
    }
    for (final _World planet in _planets!) {
      final point = _place(planet.track.radiusAt(tick), _turns(planet, tick));
      _shine(
        point.x,
        point.y,
        planet.size * 2 + 8,
        planet.color,
        0.13 + 0.17 * planet.load,
      );
    }
  }

  /// Negative on the far half of the orbit, which passes behind the sun.
  double _height(_World world, int tick) =>
      math.sin(_turns(world, tick) * 2 * math.pi);

  void _paintSunlight() {
    final double spread = _sun * 4.6;
    for (int row = 0; row < _canvas.rows; row++) {
      final double dy = (row * 4 + 2 - _cy) / spread * 1.35;
      if (dy.abs() >= 1) continue;
      for (int column = 0; column < _canvas.columns; column++) {
        final double dx = (column * 2 + 1 - _cx) / spread;
        final double d = dx * dx + dy * dy;
        if (d >= 1) continue;
        final double glow = math.exp(-d * 5) * (1 - d);
        if (glow < 0.02) continue;
        _canvas.grounds[row * _canvas.columns + column] = blend(
          SpaceCanvas.night,
          0x7a3c12,
          glow * 0.7,
        );
      }
    }
  }

  void _paintSun(int tick) {
    _paintBall(_cx, _cy, _sun, (nx, ny, nz) {
      final double churn =
          math.sin(nx * 7 + (tick >> 2) / 5) *
          math.sin(ny * 9 - (tick >> 2) / 7 + nx * 3);
      return blend(0xe0691c, 0xfff0c8, 0.12 + 0.9 * nz * nz + 0.1 * churn);
    });
  }

  /// Fills a ball of half cells, softening the rim by coverage.
  void _paintBall(
    double x,
    double y,
    double radius,
    int Function(double nx, double ny, double nz) shade,
  ) {
    for (int half = ((y - radius) / 2).floor(); half * 2 < y + radius; half++) {
      for (
        int column = ((x - radius) / 2).floor();
        column * 2 < x + radius;
        column++
      ) {
        int inside = 0;
        double sx = 0, sy = 0;
        for (int i = 0; i < 16; i++) {
          final double px = column * 2 + 0.25 + (i & 3) * 0.5 - x;
          final double py = half * 2 + 0.25 + (i >> 2) * 0.5 - y;
          if (px * px + py * py > radius * radius) continue;
          inside++;
          sx += px;
          sy += py;
        }
        if (inside < 3) continue;
        final double nx = sx / inside / radius, ny = sy / inside / radius;
        final double nz = math.sqrt(math.max(0, 1 - nx * nx - ny * ny));
        _canvas.half(column, half, shade(nx, ny, nz), inside / 16);
      }
    }
  }

  void _paintBelt(int tick) {
    final bool young = _bodies.isEmpty;
    final double from = _planets!.isEmpty ? (young ? 0.24 : 0.42) : _beltIn;
    final int count = (_reach * (1.02 - from) * (from < _beltIn ? 24 : 9))
        .round();
    for (int i = 0; i < count; i++) {
      final int seed = cellHash(i, 613);
      final double at = (seed & 1023) / 1023;
      final double radius = from + (1.02 - from) * at;
      // Without planets the dust still shows where some would form.
      if (from < _beltIn && math.sin(radius * 34) < -0.35) continue;
      final point = _place(
        radius,
        (seed >> 10 & 4095) / 4096 +
            (tick >> 3) * 0.0034 / math.pow(radius, 1.5),
      );
      final double level = 0.26 + 0.5 * ((seed >> 22 & 255) / 255);
      _canvas.light(
        point.x.floor(),
        point.y.floor(),
        dimmed(blend(0xffb878, 0x8fa4c4, radius), level),
      );
    }
  }

  void _paintPath(_World world, int tick) {
    final double radius = world.track.radiusAt(tick);
    final double here = _turns(world, tick);
    final int steps = (radius * _reach * 1.8).ceil();
    final double tail = 0.06 + 0.32 * world.load;
    // The ring's own dots stay put; the light behind the planet moves over them.
    for (int i = 0; i < steps; i++) {
      final double behind = (here - i / steps) % 1;
      final double trail = behind < tail
          ? (8 * (1 - behind / tail)).ceil() / 8
          : 0;
      final point = _place(radius, i / steps);
      _canvas.light(
        point.x.floor(),
        point.y.floor(),
        blend(
          0x4c5d70,
          blend(world.color, 0xffffff, 0.15 * trail),
          trail * (0.6 + 0.4 * world.load),
        ),
      );
    }
  }

  void _paintRock(_World world, int tick) {
    final point = _place(world.track.radiusAt(tick), _turns(world, tick));
    final int stone = blend(world.color, 0xa9b2bd, 0.6);
    if (world.body.focused && _closed != null) {
      _paintBall(point.x, point.y, world.size, (nx, ny, nz) {
        final double lit = nz - (nx * (point.x - _cx)) / _reach * 1.4;
        return blend(dimmed(stone, 0.35), stone, lit.clamp(0, 1));
      });
      return;
    }
    final int x = point.x.floor(), y = point.y.floor();
    final int shape = world.body.name.length % 3;
    for (final (int dx, int dy) in const [(0, 0), (1, 0), (0, 1), (1, 1)]) {
      if (dx + 2 * dy == shape) continue;
      _canvas.light(x + dx, y + dy, dimmed(stone, 0.7), 170);
    }
  }

  void _paintPlanet(_World world, int tick) {
    final double turns = _turns(world, tick);
    final point = _place(world.track.radiusAt(tick), turns);
    final double size = world.size;
    _paintGlow(world, point.x, point.y);
    final double angle = turns * 2 * math.pi;
    // Sunlight, with the near half of the orbit lit a little from the front so
    // that a planet never turns fully dark.
    final double lx = -math.cos(angle);
    final double ly = -math.sin(angle) * _squash;
    final double lz = -math.sin(angle) * _depth * 0.55 + 0.35;
    final double length = math.sqrt(lx * lx + ly * ly + lz * lz);
    final int seed = cellHash(world.body.name.hashCode & 0xffff, 5);
    final double bands = 3.5 + (seed & 3);
    final int day = blend(world.color, 0xffffff, 0.12);
    final int night = blend(0x0b1119, world.color, 0.2);
    _paintBall(point.x, point.y, size, (nx, ny, nz) {
      final double lit = (nx * lx + ny * ly + nz * lz) / length;
      final double band = size > 4 ? 0.1 * math.sin(ny * bands + nx + seed) : 0;
      return blend(night, day, (0.12 + lit * 1.05 + band).clamp(0, 1));
    });
    if (_ringed(world)) _paintRing(point.x, point.y, world);
  }

  /// Some of the larger planets carry rings, so the big ones do not all match.
  static bool _ringed(_World world) =>
      world.size > 4.5 && cellHash(world.body.name.length, 5) & 3 == 1;

  void _paintRing(double x, double y, _World world) {
    final int color = blend(world.color, 0xf0e4cc, 0.6);
    for (int i = 0; i < 240; i++) {
      final int angle = (i >> 1) * Turn.steps ~/ 120;
      final double reach = world.size * (i.isEven ? 1.5 : 1.72);
      final double along = reach * Turn.cos[angle];
      final double across = reach * 0.3 * Turn.sin[angle];
      final double dx = along * 0.97 - across * 0.24;
      final double dy = across * 0.97 - along * 0.24;
      if (dx * dx + dy * dy > world.size * world.size) {
        _canvas.light(
          (x + dx).floor(),
          (y + dy).floor(),
          dimmed(color, 0.7),
          210,
        );
      } else if (across > 0 && i.isOdd) {
        _canvas.half(
          ((x + dx) / 2).floor(),
          ((y + dy) / 2).floor(),
          color,
          0.5,
        );
      }
    }
  }

  void _paintGlow(_World world, double x, double y) => _shine(
    x,
    y,
    world.size * (1.5 + 0.9 * world.load) + 3,
    world.color,
    0.06 + 0.17 * world.load,
  );

  /// A round glow that thins out toward [spread].
  void _shine(double x, double y, double spread, int color, double strength) {
    for (int row = ((y - spread) / 4).floor(); row * 4 < y + spread; row++) {
      if (row < 0 || row >= _canvas.rows) continue;
      for (
        int column = ((x - spread) / 2).floor();
        column * 2 < x + spread;
        column++
      ) {
        if (column < 0 || column >= _canvas.columns) continue;
        final double dx = (column * 2 + 1 - x) / spread;
        final double dy = (row * 4 + 2 - y) / spread;
        final double d = dx * dx + dy * dy;
        if (d >= 1) continue;
        final int cell = row * _canvas.columns + column;
        _canvas.grounds[cell] = blend(
          _canvas.grounds[cell],
          color,
          strength * (1 - d) * (1 - d),
        );
      }
    }
  }

  /// Corner marks around the selected server, and a slow pulse around one with
  /// an operation under way.
  void _paintMarks(_World world, int tick) {
    if (!world.body.pending && !world.body.focused) return;
    final (:double x, :double y) = _place(
      world.track.radiusAt(tick),
      _turns(world, tick),
    );
    if (world.body.pending) {
      final double beat = tick % 20 / 20;
      final double radius = world.size + 2 + 7 * beat;
      final int color = dimmed(0xffc45c, 0.9 * (1 - beat));
      final int steps = (radius * 6).ceil();
      for (int i = 0; i < steps; i++) {
        final int angle = i * Turn.steps ~/ steps;
        _canvas.light(
          (x + radius * Turn.cos[angle]).floor(),
          (y + radius * Turn.sin[angle]).floor(),
          color,
          215,
        );
      }
    }
    if (!world.body.focused) return;
    final int reach = (world.size + 3.5).round();
    final int arm = math.max(2, reach ~/ 2);
    final int mx = x.floor(), my = y.floor();
    for (int i = 0; i <= arm; i++) {
      for (final int sx in const [-1, 1]) {
        for (final int sy in const [-1, 1]) {
          _canvas
            ..light(mx + sx * (reach - i), my + sy * reach, 0x9fe4ff, 230)
            ..light(mx + sx * reach, my + sy * (reach - i), 0x9fe4ff, 230);
        }
      }
    }
  }

  /// Room a name leaves around a body, marks and rings included.
  static double _clearance(_World world) => math.max(
    world.size + (world.body.focused ? 4 : 0),
    _ringed(world) ? world.size * 1.8 : 0,
  );

  void _paintNames(int tick, Uint8List closed) {
    _taken.setAll(0, closed);
    void take(double x, double y, double radius) {
      for (int row = ((y - radius) / 4).floor(); row * 4 < y + radius; row++) {
        if (row < 0 || row >= _canvas.rows) continue;
        for (
          int column = ((x - radius) / 2).floor();
          column * 2 < x + radius;
          column++
        ) {
          if (column < 0 || column >= _canvas.columns) continue;
          _taken[row * _canvas.columns + column] = 1;
        }
      }
    }

    take(_cx, _cy, _sun);
    // The names already on show go first, so that newcomers wait for a gap.
    final List<_World> named = [], waiting = [];
    for (final _World world in [..._planets!, ..._rocks!]) {
      final point = _place(world.track.radiusAt(tick), _turns(world, tick));
      take(point.x, point.y, _clearance(world));
      if (world.body.focused) {
        named.insert(0, world);
      } else if (world.body.live) {
        (_memory._sides.containsKey(world.body.name) ? named : waiting).add(
          world,
        );
      }
    }
    final int most = (_canvas.columns * _canvas.rows ~/ 400).clamp(2, 8);
    int shown = 0;
    for (final _World world in named.followedBy(waiting)) {
      if (shown == most) break;
      if (_paintName(world, tick, closed)) shown++;
    }
  }

  bool _paintName(_World world, int tick, Uint8List closed) {
    final bool focused = world.body.focused;
    final int width = _canvas.columns, rows = _canvas.rows;
    final List<int> name = [
      for (final int rune in world.body.name.runes)
        rune > 0xffff || runeColumns(rune) != 1 ? 0x3f : rune,
    ];
    final int most = math.min(28, width - 2);
    if (most < 4) return false;
    if (name.length > most) name.replaceRange(most - 1, name.length, [0x2026]);
    final point = _place(world.track.radiusAt(tick), _turns(world, tick));
    final int column = point.x ~/ 2;
    final int row = (point.y ~/ 4).clamp(0, rows - 1);
    final double clear = _clearance(world);
    final int beside = (clear / 2).ceil() + 1, under = (clear / 4).ceil() + 1;
    final int centered = (column - name.length ~/ 2).clamp(
      1,
      width - 1 - name.length,
    );
    final List<(int, int)> places = [
      (column + beside + 1, row),
      (column - beside - name.length, row),
      (centered, row + under),
      (centered, row - under),
      // The selected server is always named, on the nearest line with room.
      if (focused)
        for (int away = under + 1; away < rows; away++) ...[
          (centered, row + away),
          (centered, row - away),
        ],
    ];
    bool put(int side, int margin, Uint8List blocked) {
      final (int x, int y) = places[side];
      // Beside its planet a name only needs the room on its far side.
      final int left = side == 0 ? 1 : margin, right = side == 1 ? 1 : margin;
      if (!_fits(x - left, y, left + name.length + right, blocked)) {
        return false;
      }
      _write(name, x, y, world, focused);
      _memory._sides[world.body.name] = side;
      return true;
    }

    // A name stays where it is while it can and only moves to a place with room
    // to spare, or it would hop from side to side as planets pass.
    final int? known = _memory._sides[world.body.name];
    if (known != null && known < places.length && put(known, 1, _taken)) {
      return true;
    }
    for (final (int margin, Uint8List blocked) in [
      (4, _taken),
      // With no free line left, the selected name covers other bodies.
      if (focused) ...[(1, _taken), (1, closed)],
    ]) {
      for (int side = 0; side < places.length; side++) {
        if (put(side, margin, blocked)) return true;
      }
    }
    _memory._sides.remove(world.body.name);
    return false;
  }

  /// Whether [length] cells from [x] are in view and not [blocked].
  bool _fits(int x, int y, int length, Uint8List blocked) {
    if (y < 0 || y >= _canvas.rows) return false;
    if (x < 0 || x + length > _canvas.columns) return false;
    for (int column = x; column < x + length; column++) {
      if (blocked[y * _canvas.columns + column] != 0) return false;
    }
    return true;
  }

  void _write(List<int> name, int x, int y, _World world, bool focused) {
    final int color = focused
        ? 0xe6edf5
        : dimmed(blend(world.color, 0xc4d0dc, 0.6), 0.66);
    for (int i = 0; i < name.length; i++) {
      _canvas.glyph(x + i, y, name[i], color);
      _taken[y * _canvas.columns + x + i] = 1;
    }
    // Keeps dust and orbit lines from running into the word.
    for (final int side in [x - 1, x + name.length]) {
      _canvas.glyph(side, y, 0x20, color);
    }
  }
}
