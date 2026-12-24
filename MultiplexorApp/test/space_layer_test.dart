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

final RegExp drawn = RegExp(r'[\u2801-\u28ff\u2580\u2584]');
const List<SpaceScene> scenes = [
  SpaceScene.galaxy,
  SpaceScene.orbit,
  SpaceScene.blackHole,
  SpaceScene.warp,
];

/// A dashboard in miniature: text and a chart above, an open area with a title
/// and a border, and a footer.
({List<String> rows, int top, int bottom}) page(
  MonitorTheme theme,
  int columns,
  int lines,
) {
  final int top = lines ~/ 4, bottom = lines - 3;
  String fill(String left, String right) => theme.surface(
    left + ' ' * (columns - left.length - right.length) + right,
    theme.canvas,
  );
  return (
    rows: [
      for (int y = 0; y < lines; y++)
        if (y == 1)
          theme.surface('CPU ${'\u2846\u28c0'.padRight(columns - 4)}', '')
        else if (y == top + 1)
          fill('| ${theme.paint('Selected', theme.accent)}', '|')
        else if (y >= top && y < bottom)
          fill('|', '|')
        else
          fill('Label $y', 'Value'),
    ],
    top: top,
    bottom: bottom,
  );
}

NebulaLayer layerOf(
  MonitorTheme theme,
  int columns,
  int lines,
  SpaceBackground? space, {
  bool open = true,
}) {
  final (:List<String> rows, :int top, :int bottom) = page(
    theme,
    columns,
    lines,
  );
  return NebulaLayer(
    [for (final String row in rows) Ansi.padVisible(row, columns)],
    columns,
    theme,
    openTop: open ? top : null,
    openBottom: open ? bottom : null,
    space: space,
    bodies: const [
      SpaceBody(
        name: 'alpha',
        tone: '\x1b[38;2;90;200;250m',
        live: true,
        load: 0.6,
        size: 0.8,
      ),
      SpaceBody(
        name: 'beta',
        tone: '\x1b[38;5;114m',
        live: true,
        load: 0.1,
        size: 0.3,
        pending: true,
      ),
      SpaceBody(name: 'gamma', tone: '', live: false, focused: true),
    ],
  );
}

void main() {
  test('cycle walks every scene and wraps through off', () {
    final SpaceBackground space = SpaceBackground();
    final List<SpaceScene> seen = [];
    for (int i = 0; i < SpaceScene.values.length; i++) {
      seen.add(space.scene);
      expect(space.active(truecolor), space.scene != SpaceScene.off);
      space.cycle();
    }
    expect(seen, SpaceScene.values);
    expect(space.scene, SpaceScene.galaxy);
  });

  test('terminals without the palette or glyphs get no scene', () {
    final MonitorTheme plain = MonitorTheme.plainAscii();
    final SpaceBackground space = SpaceBackground();
    expect(space.active(plain), isFalse);
    final NebulaLayer layer = NebulaLayer(['a${' ' * 40}b'], 42, plain);
    expect(layer.rowsAt(9), layer.rows);
  });

  test('off leaves every row as it was', () {
    final NebulaLayer layer = layerOf(
      truecolor,
      120,
      36,
      SpaceBackground()..scene = SpaceScene.off,
    );
    expect(layer.rowsAt(40), layer.rows);
  });

  for (final SpaceScene scene in scenes) {
    test('${scene.label} keeps the width, the text and the chart', () {
      for (final MonitorTheme theme in [truecolor, indexed]) {
        for (final (int w, int h) in [
          (20, 8),
          (80, 24),
          (141, 44),
          (200, 55),
        ]) {
          final SpaceBackground space = SpaceBackground()..scene = scene;
          final NebulaLayer layer = layerOf(theme, w, h, space);
          for (final int tick in [0, 1, 60, 1501]) {
            if (tick == 60) space.signal(SpaceSignal.failed);
            final List<String> rows = layer.rowsAt(tick);
            expect(rows, hasLength(h));
            expect(rows.map(Ansi.visibleLength).toSet(), {w});
            expect(rows[1], layer.rows[1]);
            for (int y = 0; y < h; y++) {
              final String before = Ansi.strip(layer.rows[y]);
              final String after = Ansi.strip(rows[y]);
              for (int x = 0; x < w; x++) {
                if (before[x] == ' ' && !_besideText(before, x)) continue;
                expect(after[x], before[x], reason: 'row $y column $x');
              }
            }
          }
        }
      }
    });

    test('${scene.label} depends on the tick alone', () {
      final SpaceBackground space = SpaceBackground()..scene = scene;
      final NebulaLayer layer = layerOf(truecolor, 100, 30, space);
      final Map<int, List<String>> first = {
        for (int tick = 200; tick < 212; tick++) tick: layer.rowsAt(tick),
      };
      expect(layer.rowsAt(205), first[205]);
      // Another size in between throws the cached geometry away.
      layerOf(truecolor, 70, 20, space).rowsAt(206);
      expect(layerOf(truecolor, 100, 30, space).rowsAt(207), first[207]);
      expect(
        {for (final rows in first.values) rows.join()}.length,
        inExclusiveRange(4, 13),
      );
    });

    test('${scene.label} stays darker than the text around it', () {
      final NebulaLayer layer = layerOf(
        truecolor,
        140,
        44,
        SpaceBackground()..scene = scene,
      );
      final double text = _brightness(truecolor.text);
      for (final int tick in [0, 300, 1500]) {
        int cells = 0, bright = 0;
        for (final String row in layer.rowsAt(tick).sublist(13, 41)) {
          double ink = 0;
          for (final Match match in _parts.allMatches(row)) {
            final String part = match[0]!;
            if (part.startsWith('\x1b[38;2;')) ink = _brightness(part);
            if (part.startsWith('\x1b')) continue;
            cells++;
            if (drawn.hasMatch(part) && ink > text) bright++;
          }
        }
        expect(bright / cells, lessThan(0.05), reason: 'tick $tick');
      }
    });
  }

  test('an open scene on a transparent page lets the terminal through', () {
    for (final MonitorTheme theme in [truecolor, indexed]) {
      for (final SpaceScene scene in scenes) {
        final SpaceBackground space = SpaceBackground()
          ..scene = scene
          ..transparent = true;
        final NebulaLayer layer = layerOf(space.themed(theme), 140, 44, space);
        final int top = layer.openTop!, bottom = layer.openBottom!;
        int cells = 0, painted = 0, lit = 0;
        for (final int tick in [0, 200]) {
          final List<String> rows = layer.rowsAt(tick);
          expect(rows.join(), isNot(contains(theme.canvas)));
          for (final String row in rows.sublist(top, bottom)) {
            bool ground = false;
            for (final Match match in _parts.allMatches(row)) {
              final String part = match[0]!;
              if (part.startsWith('\x1b[48;')) ground = true;
              if (part == '\x1b[49m' || part == Ansi.reset) ground = false;
              if (part.startsWith('\x1b')) continue;
              cells++;
              if (ground) painted++;
              if (drawn.hasMatch(part)) lit++;
            }
          }
        }
        expect(lit, greaterThan(200), reason: scene.label);
        // Only a solid shape, such as a planet, has cells of its own.
        expect(painted / cells, lessThan(0.05), reason: scene.label);
      }
    }
  });

  test('text around an open area only ever gets single dim dots', () {
    final RegExp single = RegExp(
      '[\u2801\u2802\u2804\u2808\u2810\u2820\u2840\u2880]',
    );
    for (final SpaceScene scene in scenes) {
      for (final bool open in [false, true]) {
        final SpaceBackground space = SpaceBackground()..scene = scene;
        // Without an open area, only a page with no shared scene stays plain.
        final NebulaLayer layer = layerOf(
          truecolor,
          160,
          40,
          open ? space : null,
          open: open,
        );
        final int top = open ? layer.openTop! : 40;
        final int bottom = open ? layer.openBottom! : 40;
        int stars = 0;
        for (int tick = 0; tick < 60; tick++) {
          if (tick == 20) SpaceSignal.values.forEach(space.signal);
          final List<String> rows = layer.rowsAt(tick);
          for (int y = 0; y < 40; y++) {
            if (y == 1 || y >= top && y < bottom) continue;
            final String row = rows[y];
            final int dots = drawn.allMatches(row).length;
            expect(single.allMatches(row).length, dots);
            expect(
              '\x1b[48'.allMatches(row).length,
              '\x1b[48'.allMatches(layer.rows[y]).length,
            );
            if (tick == 0) stars += dots;
          }
        }
        expect(stars / (160 * (open ? 13 : 39)), inExclusiveRange(0.004, 0.04));
      }
    }
  });

  test('stars twinkle now and then, a few at a time', () {
    final NebulaLayer layer = layerOf(truecolor, 160, 40, null, open: false);
    int changed = 0;
    List<String> last = layer.rowsAt(0);
    for (int tick = 1; tick < 200; tick++) {
      final List<String> next = layer.rowsAt(tick);
      for (int y = 0; y < 40; y++) {
        if (next[y] != last[y]) changed++;
      }
      last = next;
    }
    expect(changed / 199, inExclusiveRange(0.2, 14));
  });
}

final RegExp _parts = RegExp(r'\x1b\[[0-9;:]*m|[^\x1b]');

double _brightness(String escape) {
  final List<int> channels = [
    for (final Match match in RegExp(
      r'\d+',
    ).allMatches(escape.substring(escape.indexOf('38;2;') + 5)))
      int.parse(match[0]!),
  ];
  return 0.3 * channels[0] + 0.59 * channels[1] + 0.11 * channels[2];
}

bool _besideText(String row, int x) {
  for (int near = x - 2; near <= x + 2; near++) {
    if (near >= 0 && near < row.length && row[near] != ' ') return true;
  }
  return false;
}
