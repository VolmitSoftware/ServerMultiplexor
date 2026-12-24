import 'dart:math' as math;

import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/space.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

final MonitorTheme truecolor = MonitorTheme.detect(
  env: {'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);
final MonitorTheme indexed = MonitorTheme.detect(
  env: {'TERM': 'xterm-256color', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

final List<SpaceScene> scenes = [
  for (final SpaceScene scene in SpaceScene.values)
    if (scene != SpaceScene.off) scene,
];

/// A dashboard without an open area: a header, a table, figures over a chart,
/// a console and a footer.
List<String> dashboard(MonitorTheme theme, int columns, int lines) {
  String line(String left, String right, String background) => theme.surface(
    left +
        ' ' * (columns - Ansi.visibleLength(left) - Ansi.visibleLength(right)) +
        right,
    background,
  );
  final String chart = theme.paint('\u2846\u28c0\u2812' * 6, theme.accent);
  return [
    for (int y = 0; y < lines; y++)
      if (y < 2)
        line(
          '${theme.bold}${theme.accent}TITLE${theme.reset}  東京',
          '${theme.primaryButton} New ${theme.reset}',
          theme.canvas,
        )
      else if (y < lines ~/ 4)
        line(
          y == 3 ? '\x1b[1;4;38;5;114mrow\x1b[24m $y\x1b[0m' : 'row $y',
          theme.paint('26.4', theme.muted),
          y == 3
              ? theme.selectionBar
              : y.isEven
              ? theme.listRow
              : theme.listRowAlternate,
        )
      else if (y < lines * 5 ~/ 8)
        y % 4 == 3
            ? line('  $chart   $chart', '', theme.canvas)
            : line(
                '  ${theme.paint('TPS', theme.muted)}  19.8',
                theme.paint('15m', theme.faint),
                theme.canvas,
              )
      else if (y < lines - 3)
        line('[12:00] output $y', '', theme.listRow)
      else
        line('q ${theme.paint('Quit', theme.muted)}', '20:15', theme.canvas),
  ];
}

NebulaLayer layerOf(
  MonitorTheme theme,
  int columns,
  int lines,
  SpaceBackground space,
) => NebulaLayer(
  dashboard(theme, columns, lines),
  columns,
  theme,
  space: space,
  bodies: [
    for (int i = 0; i < 7; i++)
      SpaceBody(
        name: 'server-$i',
        tone: i.isEven ? theme.accent : theme.ok,
        live: i != 3,
        focused: i == 1,
        load: i / 6,
        size: i / 6,
      ),
  ],
);

typedef Cell = ({String glyph, String ink, String ground, Set<int> marks});

/// What a terminal would show for [row], cell by cell.
List<Cell> cellsOf(String row) {
  final List<Cell> cells = [];
  String ink = '39', ground = '49';
  Set<int> marks = {};
  for (final Match match in RegExp(
    r'\x1b\[([0-9;]*)m|[^\x1b]',
    unicode: true,
  ).allMatches(row)) {
    final String? codes = match[1];
    if (codes == null) {
      final String glyph = match[0]!;
      for (int i = 0; i < Ansi.visibleLength(glyph); i++) {
        cells.add((
          glyph: i == 0 ? glyph : '',
          ink: ink,
          ground: ground,
          marks: marks,
        ));
      }
      continue;
    }
    final List<int> list = [
      for (final String code in codes.split(';')) int.tryParse(code) ?? 0,
    ];
    for (int i = 0; i < list.length; i++) {
      final int code = list[i];
      if (code == 0) {
        ink = '39';
        ground = '49';
        marks = {};
      } else if (code == 38 || code == 48) {
        final int length = list[i + 1] == 2 ? 5 : 3;
        final String color = list.skip(i).take(length).join(';');
        if (code == 38) ink = color;
        if (code == 48) ground = color;
        i += length - 1;
      } else if (code == 24) {
        marks = {...marks}..remove(4);
      } else {
        marks = {...marks, code};
      }
    }
  }
  return cells;
}

String codesOf(String escape) => escape.substring(2, escape.length - 1);

double luminance(String color) {
  final List<double> parts = [
    for (final String part in color.split(';').skip(2))
      () {
        final double share = int.parse(part) / 255;
        return share <= 0.04045
            ? share / 12.92
            : math.pow((share + 0.055) / 1.055, 2.4).toDouble();
      }(),
  ];
  return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2];
}

double contrast(String ink, double ground) =>
    (luminance(ink) + 0.05) / (ground + 0.05);

void main() {
  for (final SpaceScene scene in scenes) {
    test('${scene.label} leaves text, chart and surfaces as they were', () {
      for (final MonitorTheme theme in [truecolor, indexed]) {
        final String canvas = codesOf(theme.canvas);
        for (final (int w, int h) in [(56, 18), (100, 30), (186, 48)]) {
          final SpaceBackground space = SpaceBackground()..scene = scene;
          final NebulaLayer layer = layerOf(theme, w, h, space);
          final List<List<Cell>> before = layer.rows.map(cellsOf).toList();
          for (final int tick in [0, 5, 300, 303, 309, 900]) {
            if (tick == 300) SpaceSignal.values.forEach(space.signal);
            final List<String> rows = layer.rowsAt(tick);
            expect(rows.map(Ansi.visibleLength).toSet(), {w});
            for (int y = 0; y < h; y++) {
              final List<Cell> now = cellsOf(rows[y]);
              for (int x = 0; x < w; x++) {
                final Cell was = before[y][x], shown = now[x];
                final String where = '${theme.depth} $w x $h, $y:$x at $tick';
                if (was.ground != canvas || theme == indexed) {
                  expect(shown.ground, was.ground, reason: where);
                }
                if (shown.glyph != was.glyph) {
                  expect(was.glyph, ' ', reason: where);
                  expect(shown.glyph, matches(RegExp('[\u2801-\u28ff]')));
                  for (int near = x - 2; near <= x + 2; near++) {
                    if (near < 0 || near >= w) continue;
                    expect(before[y][near].glyph, ' ', reason: where);
                  }
                } else if (was.glyph != ' ') {
                  expect(shown.ink, was.ink, reason: where);
                  expect(shown.marks, was.marks, reason: where);
                }
              }
            }
          }
        }
      }
    });

    test('${scene.label} keeps every tone readable for hundreds of ticks', () {
      final SpaceBackground space = SpaceBackground()..scene = scene;
      final NebulaLayer layer = layerOf(truecolor, 160, 44, space);
      final String canvas = codesOf(truecolor.canvas);
      final Set<String> own = {
        for (final String row in layer.rows)
          for (final Cell cell in cellsOf(row)) cell.ground,
      };
      double brightest = 0;
      final Set<String> tints = {};
      for (int tick = 0; tick < 400; tick += 3) {
        if (tick == 201) SpaceSignal.values.forEach(space.signal);
        for (final Match match in RegExp(
          r'\x1b\[(48;2;[0-9;]*)m',
        ).allMatches(layer.rowsAt(tick).join())) {
          if (own.contains(match[1])) continue;
          tints.add(match[1]!);
        }
      }
      for (final String tint in tints) {
        brightest = math.max(brightest, luminance(tint));
      }
      expect(tints.length, greaterThan(20));
      expect(brightest, greaterThan(luminance(canvas) * 3));
      for (final String tone in [
        truecolor.muted,
        truecolor.faint,
        truecolor.text,
        truecolor.accent,
        truecolor.ok,
        truecolor.warn,
        truecolor.crit,
        truecolor.danger,
        truecolor.info,
      ]) {
        expect(contrast(codesOf(tone), brightest), greaterThan(4.5));
      }
      expect(contrast(codesOf(truecolor.muted), brightest), greaterThan(8));
    });

    test('${scene.label} shows its dots weaker than any label', () {
      final NebulaLayer layer = layerOf(
        truecolor,
        160,
        44,
        SpaceBackground()..scene = scene,
      );
      final double label = luminance(codesOf(truecolor.faint));
      int dots = 0;
      for (final int tick in [0, 150, 700]) {
        final List<String> rows = layer.rowsAt(tick);
        for (int y = 0; y < rows.length; y++) {
          if (Ansi.strip(layer.rows[y]).contains('\u2846')) continue;
          for (final Cell cell in cellsOf(rows[y])) {
            if (!RegExp('[\u2801-\u28ff]').hasMatch(cell.glyph)) continue;
            dots++;
            expect(luminance(cell.ink), lessThan(label * 0.6));
          }
        }
      }
      expect(dots, greaterThan(60));
    });

    test('${scene.label} behind text depends on the tick alone', () {
      final SpaceBackground space = SpaceBackground()..scene = scene;
      final NebulaLayer layer = layerOf(truecolor, 100, 30, space);
      final Map<int, List<String>> first = {
        for (int tick = 200; tick < 216; tick++) tick: layer.rowsAt(tick),
      };
      expect(layer.rowsAt(205), first[205]);
      layerOf(truecolor, 70, 20, space).rowsAt(206);
      expect(layerOf(truecolor, 100, 30, space).rowsAt(207), first[207]);
      expect(first[215], isNot(first[200]));
    });

    test('${scene.label} moves behind text as one picture', () {
      for (final bool transparent in [false, true]) {
        final SpaceBackground space = SpaceBackground()
          ..scene = scene
          ..transparent = transparent;
        final NebulaLayer layer = layerOf(
          space.themed(truecolor),
          186,
          48,
          space,
        );
        List<String> last = layer.rowsAt(400);
        final List<int> moves = [];
        for (int tick = 401; tick <= 440; tick++) {
          final List<String> next = layer.rowsAt(tick);
          if ([
            for (int y = 0; y < 48; y++) next[y] != last[y],
          ].contains(true)) {
            moves.add(tick);
          }
          last = next;
        }
        expect(moves.length, inInclusiveRange(5, 20));
        final int step = moves[1] - moves[0];
        expect(moves.map((int tick) => tick % step).toSet(), hasLength(1));
      }
    });

    test('${scene.label} stands still when it is not animated', () {
      for (final bool open in [false, true]) {
        final SpaceBackground space = SpaceBackground()
          ..scene = scene
          ..animated = false;
        final NebulaLayer layer = NebulaLayer(
          open
              ? List.filled(30, truecolor.surface(' ' * 100, truecolor.canvas))
              : dashboard(truecolor, 100, 30),
          100,
          truecolor,
          openTop: open ? 4 : null,
          openBottom: open ? 26 : null,
          space: space,
        );
        final List<String> first = layer.rowsAt(7);
        expect(first, isNot(layer.rows));
        SpaceSignal.values.forEach(space.signal);
        for (final int tick in [8, 9, 40, 900]) {
          expect(layer.rowsAt(tick), first);
        }
      }
    });

    test('${scene.label} on a transparent page paints no background', () {
      for (final MonitorTheme theme in [truecolor, indexed]) {
        final SpaceBackground space = SpaceBackground()
          ..scene = scene
          ..transparent = true;
        final MonitorTheme clear = space.themed(theme);
        final NebulaLayer layer = layerOf(clear, 160, 44, space);
        final Set<String> solid = {
          codesOf(theme.selectionBar),
          codesOf(
            theme.primaryButton.substring(
              0,
              theme.primaryButton.indexOf('m') + 1,
            ),
          ),
        };
        int overTable = 0, overLog = 0;
        for (final int tick in [0, 60, 300, 306]) {
          if (tick == 300) SpaceSignal.values.forEach(space.signal);
          final List<String> rows = layer.rowsAt(tick);
          for (int y = 0; y < rows.length; y++) {
            final List<Cell> was = cellsOf(layer.rows[y]);
            for (final (int x, Cell cell) in cellsOf(rows[y]).indexed) {
              expect(cell.ground, anyOf('49', isIn(solid)));
              expect(cell.ground, was[x].ground);
              if (cell.glyph == was[x].glyph) continue;
              expect(was[x].glyph, ' ');
              if (y >= 4 && y < 11) overTable++;
              if (y >= 28 && y < 41) overLog++;
            }
          }
        }
        expect(overTable, greaterThan(0));
        expect(overLog, greaterThan(0));
      }
    });
  }

  test('a glow reaches under text and chart', () {
    final NebulaLayer layer = layerOf(truecolor, 140, 44, SpaceBackground());
    final String canvas = codesOf(truecolor.canvas);
    int text = 0, chart = 0;
    for (final String row in layer.rowsAt(40)) {
      final bool plotted = row.contains('\u2846');
      for (final Cell cell in cellsOf(row)) {
        if (cell.glyph.trim().isEmpty || cell.ground == canvas) continue;
        if (plotted) chart++;
        if (!plotted && RegExp('[A-Za-z0-9]').hasMatch(cell.glyph)) text++;
      }
    }
    expect(text, greaterThan(0));
    expect(chart, greaterThan(0));
  });

  test('a started server shows brighter than the scene, then is gone', () {
    for (final SpaceScene scene in scenes) {
      final SpaceBackground quiet = SpaceBackground()..scene = scene;
      final SpaceBackground eventful = SpaceBackground()..scene = scene;
      final NebulaLayer calm = layerOf(truecolor, 140, 44, quiet);
      final NebulaLayer busy = layerOf(truecolor, 140, 44, eventful);
      double brightest(List<String> rows) {
        double most = 0;
        for (final String row in rows) {
          if (row.contains('\u2846')) continue;
          for (final Cell cell in cellsOf(row)) {
            if (!RegExp('[\u2801-\u28ff]').hasMatch(cell.glyph)) continue;
            most = math.max(most, luminance(cell.ink));
          }
        }
        return most;
      }

      eventful.signal(SpaceSignal.started);
      int seen = 0;
      for (int tick = 100; tick < 118; tick++) {
        final double scenery = brightest(calm.rowsAt(tick));
        if (brightest(busy.rowsAt(tick)) > scenery * 1.5) seen++;
      }
      expect(seen, greaterThan(8), reason: scene.label);
      expect(busy.rowsAt(130), calm.rowsAt(130));
    }
  });

  test('orbit names nobody behind text', () {
    final NebulaLayer layer = layerOf(
      truecolor,
      140,
      44,
      SpaceBackground()..scene = SpaceScene.orbit,
    );
    for (int tick = 0; tick < 200; tick += 20) {
      expect(
        layer.rowsAt(tick).map(Ansi.strip).join(),
        isNot(contains('server-')),
      );
    }
  });

  test('a page that shares no scene gets stars and no glow', () {
    final List<String> rows = dashboard(truecolor, 160, 40);
    final List<String> shown = NebulaLayer(rows, 160, truecolor).rowsAt(30);
    Set<String> grounds(List<String> of) => {
      for (final String row in of)
        for (final Cell cell in cellsOf(row)) cell.ground,
    };
    expect(grounds(shown), grounds(rows));
    expect(shown, isNot(rows));
  });
}
