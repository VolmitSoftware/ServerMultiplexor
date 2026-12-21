import 'dart:math' as math;
import 'dart:typed_data';

import 'ansi.dart';
import 'theme.dart';

/// Shared by the dashboards for the lifetime of one interactive session.
final class SpaceBackground {
  static const id = 'app:space';
  bool enabled = true;

  void toggle() => enabled = !enabled;
  bool active(MonitorTheme theme) => enabled && NebulaLayer.supported(theme);
  String get commandLabel =>
      enabled ? 'Hide space background' : 'Show space background';

  String button(MonitorTheme theme, {required bool hot}) {
    if (!NebulaLayer.supported(theme)) return '';
    return theme.paint(
      enabled ? '[x] SPACE' : '[ ] SPACE',
      hot
          ? theme.bold + theme.textStrong
          : enabled
          ? theme.accent
          : theme.muted,
    );
  }
}

typedef _Gap = ({int start, int end, int column, String restore});

/// A terminal cell can only display one glyph. Keep the original ANSI row
/// and composite dust into its open spaces without touching labels or plots.
final class NebulaLayer {
  NebulaLayer(
    this.rows,
    this.columns,
    this.theme, {
    this.openTop,
    this.openBottom,
  });

  static const interval = Duration(milliseconds: 100);
  static bool supported(MonitorTheme theme) =>
      !theme.glyphs.isAscii && theme.panel.isNotEmpty;

  final List<String> rows;
  final int columns;
  final MonitorTheme theme;
  final int? openTop, openBottom;

  // The geometry stays the same across most telemetry and pointer updates.
  // Share the immutable orbits and keep only the most recent size cached.
  static _Spiral? _lastField;
  late final _Spiral _field = _orbits();
  _Spiral _orbits() {
    final cached = _lastField;
    if (cached != null &&
        cached.width == columns &&
        cached.height == rows.length) {
      return cached;
    }
    return _lastField = _Spiral(columns, rows.length);
  }

  static final _runs = RegExp(r'\x1b\[[0-9;:]*m| {5,}');
  static final _plot = RegExp(r'[\u2800-\u28ff]');
  late final _openings = rows.map(_gaps).toList(growable: false);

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

  List<String> rowsAt(int tick) {
    if (rows.isEmpty || columns <= 0 || !supported(theme)) return rows;
    final dots = _field.project(tick);
    final rgb = theme.depth == ColorDepth.truecolor;
    return List.generate(rows.length, (y) {
      final row = rows[y];
      final gaps = _openings[y];
      if (gaps.isEmpty) return row;
      final open =
          openTop != null && y >= openTop! && y < (openBottom ?? rows.length);
      final palette = open
          ? (rgb ? _ice : _indexed)
          : (rgb ? _mist : _mistIndexed);
      final out = StringBuffer();
      int last = 0;
      for (final gap in gaps) {
        int previous = -1;
        for (
          int x = gap.column;
          x < gap.column + gap.end - gap.start && x < columns;
          x++
        ) {
          final mask = dots[y * columns + x];
          if (mask == 0) continue;
          final at = gap.start + x - gap.column;
          final tone = _density[mask] + (x * 5 ~/ columns) * 4;
          out.write(row.substring(last, at));
          if (tone != previous) out.write(palette[tone]);
          previous = tone;
          out.writeCharCode(0x2800 + mask);
          last = at + 1;
        }
        if (previous >= 0) out.write(gap.restore);
      }
      if (last == 0) return row;
      out.write(row.substring(last));
      return out.toString();
    }, growable: false);
  }

  static final _mist = [
    for (int i = 0; i < 5; i++) ...[
      Ansi.fgRgb(26 + 3 * i, 42 - i, 54 + 2 * i),
      Ansi.fgRgb(30 + 4 * i, 54 - i, 70 + i),
      Ansi.fgRgb(35 + 5 * i, 65 - i, 83 + i),
      Ansi.fgRgb(41 + 6 * i, 75 - i, 95 + i),
    ],
  ];
  static final _mistIndexed = [
    for (int i = 0; i < 5; i++) ...[236, 237, 238, 239],
  ].map(Ansi.fg256).toList();

  static final _density = List.generate(256, (mask) {
    int n = 0;
    while (mask != 0) {
      mask &= mask - 1;
      n++;
    }
    return n <= 1
        ? 0
        : n <= 3
        ? 1
        : n <= 5
        ? 2
        : 3;
  });
  // The cooler center bridges the teal and violet edges of the disk.
  static final _ice = [
    for (int i = 0; i < 5; i++) ...[
      Ansi.fgRgb(33 + 4 * i, 60 - i, 79 + 2 * i),
      Ansi.fgRgb(44 + 8 * i, 97 - 3 * i, 128 + 3 * i),
      Ansi.fgRgb(69 + 9 * i, 132 - 4 * i, 165 + 2 * i),
      Ansi.fgRgb(114 + 7 * i, 174 - 4 * i, 199 + i),
    ],
  ];
  static final _indexed = [
    for (int i = 0; i < 5; i++)
      ...(i < 2 ? [237, 24, 67, 110] : [237, 60, 103, 146]),
  ].map(Ansi.fg256).toList();
}

/// A tilted disk wider than the viewport. A fixed seed keeps each dust
/// particle on the same orbit when the dashboard is rebuilt or resized.
final class _Spiral {
  _Spiral(this.width, this.height) {
    final random = math.Random(731);
    double noise() =>
        random.nextDouble() + random.nextDouble() + random.nextDouble() - 1.5;
    for (int i = 0; i < width * height * 2; i++) {
      final radius = 0.035 + random.nextDouble() * 1.55;
      final arm = i.isEven ? math.pi : 0.0;
      final angle =
          arm -
          4.9 * math.log(1 + radius * 2.5) +
          noise() * (i % 4 == 0 ? 1.2 : 0.32);
      _dust.add((radius: radius, angle: angle, lift: noise() * 0.062));
    }
    for (int i = 0; i < width * height ~/ 8; i++) {
      _plot(_stars, random.nextInt(width * 2), random.nextInt(height * 4));
    }
  }
  final int width, height;
  final _dust = <({double radius, double angle, double lift})>[];
  late final _stars = Uint8List(width * height);
  static const _bits = [1, 8, 2, 16, 4, 32, 64, 128];

  void _plot(Uint8List dots, int x, int y) {
    if (x < 0 || y < 0 || x >= width * 2 || y >= height * 4) return;
    dots[(y >> 2) * width + (x >> 1)] |= _bits[(y & 3) * 2 + (x & 1)];
  }

  Uint8List project(int tick) {
    final result = Uint8List.fromList(_stars);
    final phase = tick * math.pi / 480;
    for (final p in _dust) {
      final angle = p.angle + phase + 0.17 * math.sin(phase * 2 + 4 * p.radius);
      final x = p.radius * math.cos(angle);
      final y = p.radius * math.sin(angle) - 0.42 * x + p.lift;
      _plot(
        result,
        ((1.04 + x) * width).floor(),
        ((1 + y) * height * 2).floor(),
      );
    }
    return result;
  }
}
