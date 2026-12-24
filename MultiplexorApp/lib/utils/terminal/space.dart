import 'dart:math' as math;
import 'dart:typed_data';

import 'ansi.dart';
import 'space/backdrop.dart';
import 'space/black_hole.dart';
import 'space/canvas.dart';
import 'space/galaxy.dart';
import 'space/model.dart';
import 'space/orbit.dart';
import 'space/scene_row.dart';
import 'space/signals.dart';
import 'space/sky.dart';
import 'space/warp.dart';
import 'theme.dart';

export 'space/model.dart';

/// Shared by the dashboards for the lifetime of one interactive session.
final class SpaceBackground {
  static const id = 'app:space';
  SpaceScene scene = SpaceScene.galaxy;

  /// Whether pages leave their background to the terminal.
  bool transparent = false;
  bool animated = true;
  final SignalQueue _signals = SignalQueue();
  final OrbitMemory _orbits = OrbitMemory();

  /// The moment a scene that does not move shows.
  static const int _still = 400;

  MonitorTheme themed(MonitorTheme theme) =>
      theme.withTransparency(transparent);

  bool active(MonitorTheme theme) =>
      scene != SpaceScene.off && NebulaLayer.supported(theme);

  void cycle() =>
      scene = SpaceScene.values[(scene.index + 1) % SpaceScene.values.length];

  /// Shows [s] in the next frames, whichever dashboard draws them.
  void signal(SpaceSignal s) {
    if (animated) _signals.add(s);
  }
}

typedef _Gap = ({int start, int end, int column, String restore});
typedef _View = ({int left, int top, int width, int height});
typedef _Star = ({int start, int column, int seed, String restore});

/// The scenes for one window size. Building them takes longer than a frame,
/// and most frames come from a new layer of the same size.
final class _Stage {
  _Stage(int columns, int rows, this._room)
    : canvas = SpaceCanvas(columns, rows);

  // One for open areas and one for behind text: moving the selection between
  // running and stopped servers switches back and forth.
  static _Stage? _open, _behind;

  factory _Stage.open(int columns, int rows) =>
      _open = _reuse(_open, columns, rows, null);

  factory _Stage.behind(int columns, int rows, int room) =>
      _behind = _reuse(_behind, columns, rows, room);

  static _Stage _reuse(_Stage? last, int columns, int rows, int? room) =>
      last != null &&
          last.canvas.columns == columns &&
          last.canvas.rows == rows &&
          last._room == room
      ? last
      : _Stage(columns, rows, room);

  final SpaceCanvas canvas;

  /// Behind text, how many rows in the middle show the most of the scene.
  final int? _room;
  late final Backdrop backdrop = Backdrop(canvas);
  late final Galaxy galaxy = _room == null
      ? Galaxy(canvas, sky, share: 0.47, density: 0.95)
      : Galaxy(canvas, sky, share: 0.6, density: 0.3);
  late final BlackHole blackHole = BlackHole(
    canvas,
    (_room ?? canvas.rows) * 4,
  );
  late final Warp warp = Warp(canvas);
  late final Sky sky = Sky(canvas.width, canvas.height);

  void paint(SpaceScene scene, int tick, Orbit Function() orbit) {
    switch (scene) {
      case SpaceScene.galaxy:
        galaxy.paint(canvas, tick);
      case SpaceScene.orbit:
        orbit().paint(canvas, tick);
      case SpaceScene.blackHole:
        blackHole.paint(canvas, tick);
      case SpaceScene.warp:
        warp.paint(canvas, tick);
      case SpaceScene.off:
        break;
    }
  }
}

/// Composites light into the open spaces of finished rows. A cell shows one
/// glyph, so labels and plots keep theirs: scenes fill the open area, and
/// everywhere else only single dim stars show between the text.
final class NebulaLayer {
  NebulaLayer(
    this.rows,
    this.columns,
    this.theme, {
    this.openTop,
    this.openBottom,
    SpaceBackground? space,
    this.bodies = const [],
  }) : _space = space ?? SpaceBackground(),
       _starsOnly = space == null;

  static const interval = Duration(milliseconds: 100);
  static bool supported(MonitorTheme theme) =>
      !theme.glyphs.isAscii && theme.panel.isNotEmpty;

  final List<String> rows;
  final int columns;
  final MonitorTheme theme;
  final int? openTop, openBottom;

  /// The servers the orbit scene draws.
  final List<SpaceBody> bodies;
  final SpaceBackground _space;

  /// A page that does not share the session's scene only gets stars.
  final bool _starsOnly;

  static final _runs = RegExp(r'\x1b\[[0-9;:]*m| {5,}');
  static final _plot = RegExp(r'[\u2800-\u28ff]');
  late final _openings = rows.map(_gaps).toList(growable: false);
  late final _palette = SpacePalette.of(
    theme.depth,
    transparent: theme.transparent,
  );

  List<_Gap> _gaps(String row) {
    if (_plot.hasMatch(row)) return const [];
    final gaps = <_Gap>[];
    var foreground = theme.text;
    var opaque = false;
    int previous = 0, x = 0;
    for (final match in _runs.allMatches(row)) {
      x += Ansi.visibleLength(row.substring(previous, match.start));
      previous = match.end;
      final run = match[0]!;
      if (run.startsWith('\x1b')) {
        if (run == Ansi.reset) {
          foreground = '\x1b[39m';
          opaque = false;
        } else if (run.startsWith('\x1b[48;')) {
          opaque =
              run != theme.panel &&
              run != theme.canvas &&
              run != theme.alternateRow;
        } else if (run.startsWith('\x1b[38;')) {
          foreground = run;
        }
        continue;
      }
      if (!opaque) {
        final padLeft = x == 0 ? 0 : 2;
        final padRight = x + run.length == columns ? 0 : 2;
        gaps.add((
          start: match.start + padLeft,
          end: match.end - padRight,
          column: x + padLeft,
          restore: foreground,
        ));
      }
      x += run.length;
    }
    return gaps;
  }

  /// The open area as cells, or null when there is no room for a scene.
  late final _View? _view = () {
    final int top = math.max(0, openTop ?? 0);
    final int bottom = openTop == null
        ? 0
        : math.min(openBottom ?? rows.length, rows.length);
    int left = columns, right = 0;
    for (int y = top; y < bottom; y++) {
      for (final gap in _openings[y]) {
        left = math.min(left, gap.column);
        right = math.max(right, gap.column + gap.end - gap.start);
      }
    }
    if (bottom - top < 3 || right - left < 12) return null;
    return (left: left, top: top, width: right - left, height: bottom - top);
  }();

  late final Orbit _orbit = () {
    final view = _view!;
    final Uint8List closed = Uint8List(view.width * view.height)
      ..fillRange(0, view.width * view.height, 1);
    for (int y = 0; y < view.height; y++) {
      for (final gap in _openings[view.top + y]) {
        final int from = y * view.width + gap.column - view.left;
        closed.fillRange(from, from + gap.end - gap.start, 0);
      }
    }
    final _Stage stage = _Stage.open(view.width, view.height);
    return Orbit(stage.canvas, stage.sky, bodies, _space._orbits, closed);
  }();

  List<String> rowsAt(int tick) {
    if (rows.isEmpty || columns <= 0 || !_space.active(theme)) return rows;
    if (!_space.animated) tick = SpaceBackground._still;
    final view = _view;
    final bool eventful = _space.animated && _space._signals.advance(tick);
    if (view == null && !_starsOnly) return _drawBehind(tick, eventful);
    if (view != null) _drawScene(tick, view, eventful);
    // With an open area the event passes there; otherwise between the text.
    final Map<int, Map<int, int>> sparks = eventful && view == null
        ? _sparksAt(tick)
        : const {};
    return List.generate(rows.length, (y) {
      if (view != null && y >= view.top && y < view.top + view.height) {
        return _drawnRows[y - view.top];
      }
      return _starryRow(y, tick, sparks[y]);
    }, growable: false);
  }

  SpaceScene? _drawnScene;
  int _drawnTick = -1;
  late final List<String> _drawnRows = List.of(rows);

  /// How many ticks a scene holds still. All of its rows move on together:
  /// a few at a time would show it being drawn. Glow behind text is most of
  /// what a frame sends, so it moves on less often.
  int get _hold => _view == null && _palette.glows ? 4 : 2;

  void _drawScene(int tick, _View view, bool eventful) {
    final int shown = eventful ? tick : tick ~/ _hold * _hold;
    if (_drawnScene == _space.scene && _drawnTick == shown) return;
    final SpaceCanvas canvas = _paint(shown, view);
    if (eventful) {
      _space._signals.paint(shown, (
        width: canvas.width,
        height: canvas.height,
      ), canvas.spark);
    }
    for (int y = 0; y < view.height; y++) {
      _drawnRows[y] = _compose(canvas, view, y);
    }
    _drawnScene = _space.scene;
    // A frame that caught a passing event is not the scene's own.
    _drawnTick = eventful ? -1 : shown;
  }

  SpaceCanvas _paint(int tick, _View view) {
    final _Stage stage = _Stage.open(view.width, view.height);
    stage.canvas.clear();
    stage.paint(_space.scene, tick, () => _orbit);
    return stage.canvas;
  }

  String _compose(SpaceCanvas canvas, _View view, int y) {
    final row = rows[view.top + y];
    final out = StringBuffer();
    int last = 0;
    for (final gap in _openings[view.top + y]) {
      final int from = gap.column - view.left;
      out.write(row.substring(last, gap.start));
      canvas.write(out, y, from, from + gap.end - gap.start, _palette);
      out.write(gap.restore);
      last = gap.end;
    }
    out.write(row.substring(last));
    return out.toString();
  }

  /// Dots in a gap narrower than this look like dirt between the labels.
  static const int _wide = 12;

  late final List<Uint8List> _open = [
    for (final List<_Gap> gaps in _openings)
      () {
        final Uint8List open = Uint8List(columns);
        for (final gap in gaps) {
          final int length = gap.end - gap.start;
          if (length < _wide) continue;
          open.fillRange(gap.column, math.min(gap.column + length, columns), 1);
        }
        return open;
      }(),
  ];
  late final List<SceneRow> _sceneRows = [
    for (int y = 0; y < rows.length; y++)
      SceneRow(rows[y], columns, theme, _open[y]),
  ];

  /// The tallest stretch of rows the scene shows through, with a preference
  /// for the middle of the window: that is where the scene is centred.
  late final ({double middle, int height}) _stretch = () {
    double best = 0;
    ({double middle, int height}) found = (
      middle: rows.length / 2,
      height: rows.length,
    );
    for (int top = 0; top < rows.length; top++) {
      int end = top;
      while (end < rows.length && _sceneRows[end].clear) {
        end++;
      }
      final double middle = (top + end) / 2;
      final double off = (middle - rows.length / 2).abs() / rows.length;
      final double worth = (end - top) * (1 - off);
      if (worth > best) {
        best = worth;
        found = (middle: middle, height: end - top);
      }
      top = end;
    }
    return found;
  }();

  late final _Stage _behind = () {
    final double middle = _stretch.middle;
    final int half = math.max(middle, rows.length - middle).ceil();
    return _Stage.behind(
      columns,
      half * 2,
      math.max(_stretch.height, rows.length ~/ 2),
    );
  }();
  late final Orbit _distantOrbit = Orbit(
    _behind.canvas,
    _behind.sky,
    bodies,
    _space._orbits,
    null,
  );
  late final List<bool> _sparked = List.filled(rows.length, false);

  List<String> _drawBehind(int tick, bool eventful) {
    final int shown = tick ~/ _hold * _hold;
    final bool moved = _drawnScene != _space.scene || _drawnTick != shown;
    _drawnScene = _space.scene;
    _drawnTick = shown;
    final _Stage stage = _behind;
    final int above = stage.canvas.rows ~/ 2 - _stretch.middle.floor();
    final Sparks? sparks = eventful ? Sparks(columns, rows.length) : null;
    if (sparks != null) {
      _space._signals.paint(tick, (
        width: columns * 2,
        height: rows.length * 4,
      ), sparks.add);
    }
    for (int y = 0; y < rows.length; y++) {
      final bool lit = sparks != null && sparks.reaches(y);
      if (!moved && !lit && !_sparked[y]) continue;
      _sparked[y] = lit;
      if (!lit && !_sceneRows[y].clear) {
        _drawnRows[y] = rows[y];
        continue;
      }
      final Plate plate = stage.backdrop.at(
        shown,
        _space.scene == SpaceScene.orbit ? _distantOrbit : _space.scene,
        _palette,
        () => stage.paint(_space.scene, shown, () => _distantOrbit),
      );
      _drawnRows[y] = _sceneRows[y].compose(
        _lightOf(plate, (y + above) * columns, y, lit ? sparks : null),
        _palette,
      );
    }
    return List.of(_drawnRows, growable: false);
  }

  Backlight _lightOf(Plate plate, int from, int y, Sparks? sparks) {
    final bool clear = _sceneRows[y].clear, tinted = _palette.glows;
    final int at = y * columns;
    return (
      dots: (int x) =>
          (clear ? plate.dots[from + x] : 0) | (sparks?.dots[at + x] ?? 0),
      ink: (int x) => sparks != null && sparks.dots[at + x] != 0
          ? _palette.code(sparks.inks[at + x])
          : _palette.code(plate.inks[from + x]),
      tint: (int x) {
        if (!tinted) return -1;
        final int tint = clear ? plate.tints[from + x] : SpaceCanvas.night;
        return sparks == null ? tint : sparks.over(tint, at + x);
      },
    );
  }

  /// Dots of a passing event between the text, one per cell, by row and column.
  Map<int, Map<int, int>> _sparksAt(int tick) {
    final Map<int, Map<int, int>> sparks = {};
    _space._signals.paint(tick, (width: columns * 2, height: rows.length * 4), (
      x,
      y,
      color,
    ) {
      if (x < 0 || y < 0) return;
      (sparks[y >> 2] ??= {})[x >> 1] =
          SpaceCanvas.bitAt(x, y) << 24 | dimmed(color, 0.85);
    });
    return sparks;
  }

  // Roughly one star in this many free cells.
  static const int _spacing = 44;

  late final List<List<_Star>> _stars = [
    for (int y = 0; y < rows.length; y++)
      [
        for (final gap in _openings[y])
          for (int i = 0; i < gap.end - gap.start; i++)
            if (cellHash(gap.column + i, y) % _spacing == 0)
              (
                start: gap.start + i,
                column: gap.column + i,
                seed: cellHash(gap.column + i, y + 4099),
                restore: gap.restore,
              ),
      ],
  ];
  late final List<int> _shownState = List.filled(rows.length, -1);
  late final List<String> _shownRows = List.of(rows);

  String _starryRow(int y, int tick, Map<int, int>? sparks) {
    final List<_Star> stars = _stars[y];
    if (sparks != null) return _sparkRow(y, tick, sparks);
    if (stars.isEmpty) return rows[y];
    int state = 0;
    for (final star in stars) {
      state = state * 5 + _flare(star, tick);
    }
    if (state == _shownState[y]) return _shownRows[y];
    final row = rows[y];
    final out = StringBuffer();
    int last = 0;
    for (final star in stars) {
      out
        ..write(row.substring(last, star.start))
        ..write(_starInk(star, tick))
        ..writeCharCode(0x2800 + (1 << (star.seed >> 20 & 7)))
        ..write(star.restore);
      last = star.start + 1;
    }
    out.write(row.substring(last));
    _shownState[y] = state;
    return _shownRows[y] = out.toString();
  }

  String _sparkRow(int y, int tick, Map<int, int> sparks) {
    final row = rows[y];
    final out = StringBuffer();
    int last = 0;
    final Map<int, _Star> stars = {
      for (final star in _stars[y]) star.column: star,
    };
    for (final gap in _openings[y]) {
      for (int i = 0; i < gap.end - gap.start; i++) {
        final int? spark = sparks[gap.column + i];
        final _Star? star = stars[gap.column + i];
        if (spark == null && star == null) continue;
        out
          ..write(row.substring(last, gap.start + i))
          ..write(
            spark == null
                ? _starInk(star!, tick)
                : _palette.ink(_palette.code(spark & 0xffffff)),
          )
          ..writeCharCode(
            0x2800 +
                (spark == null ? 1 << (star!.seed >> 20 & 7) : spark >> 24),
          )
          ..write(gap.restore);
        last = gap.start + i + 1;
      }
    }
    out.write(row.substring(last));
    return out.toString();
  }

  /// Steps of extra brightness, 0 for a star at rest. Only some ever flare.
  static int _flare(_Star star, int tick) =>
      star.seed & 1 == 0 ? (twinkle(star.seed, tick) * 4).round() : 0;

  String _starInk(_Star star, int tick) => _palette.ink(
    _palette.code(
      blend(
        SpaceCanvas.night,
        starColor(star.seed >> 8),
        (_palette.transparent ? 0.34 : 0.2) +
            0.12 * (star.seed >> 4 & 3) / 3 +
            0.09 * _flare(star, tick),
      ),
    ),
  );
}
