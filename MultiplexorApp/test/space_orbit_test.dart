import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/space.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

final MonitorTheme theme = MonitorTheme.detect(
  env: {'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

NebulaLayer fleet(
  SpaceBackground space,
  List<SpaceBody> bodies, {
  int columns = 140,
  int lines = 30,
}) => NebulaLayer(
  List.filled(lines, ' ' * columns),
  columns,
  theme,
  openTop: 0,
  openBottom: lines,
  space: space..scene = SpaceScene.orbit,
  bodies: bodies,
);

List<SpaceBody> servers(int count, {int? focus, double load = 0.5}) => [
  for (int i = 0; i < count; i++)
    SpaceBody(
      name: 'server-$i',
      tone: i.isEven ? theme.accent : theme.text,
      live: i % 3 != 1,
      focused: i == focus,
      load: load,
      size: i % 5 / 4,
    ),
];

final RegExp words = RegExp(r'[^\s\u2800-\u28ff\u2580\u2584]+');

typedef Label = ({String name, int column, int row});

List<Label> labelsIn(List<String> rows) => [
  for (final (int y, String row) in rows.indexed)
    for (final Match match in words.allMatches(Ansi.strip(row)))
      (name: match[0]!, column: match.start, row: y),
];

void main() {
  for (final (int count, int? focus) in [
    (0, null),
    (1, 0),
    (40, 7),
    (40, 39),
  ]) {
    test('$count servers: every name shown is whole and shown once', () {
      for (final (int w, int h) in [(40, 8), (78, 12), (140, 30), (200, 40)]) {
        final List<SpaceBody> bodies = servers(count, focus: focus);
        final NebulaLayer layer = fleet(
          SpaceBackground(),
          bodies,
          columns: w,
          lines: h,
        );
        final Set<String> names = {for (final body in bodies) body.name};
        for (int tick = 0; tick < 600; tick += 14) {
          final List<String> rows = layer.rowsAt(tick);
          final List<Label> labels = labelsIn(rows);
          final List<String> shown = [for (final label in labels) label.name];
          // A name cut by another one or by the edge would not be in the set.
          expect(names, containsAll(shown), reason: '$w x $h tick $tick');
          expect(shown.toSet(), hasLength(shown.length));
          if (focus != null) expect(shown, contains('server-$focus'));
          expect(rows.map(Ansi.visibleLength).toSet(), {w});
          expect(rows.join(), matches(RegExp(r'[\u2801-\u28ff]')));
        }
      }
    });
  }

  test('running servers other than the selected one are named too', () {
    final List<Label> labels = labelsIn(
      fleet(SpaceBackground(), servers(6, focus: 1)).rowsAt(0),
    );
    expect(labels.map((label) => label.name), contains('server-1'));
    expect(labels.length, greaterThan(2));
  });

  test('stopped servers stay unnamed until selected', () {
    for (int tick = 0; tick < 400; tick += 20) {
      final List<Label> labels = labelsIn(
        fleet(SpaceBackground(), servers(6)).rowsAt(tick),
      );
      expect(labels.map((label) => label.name), isNot(contains('server-1')));
    }
  });

  test('long and wide names are fitted to the view', () {
    final NebulaLayer layer = fleet(SpaceBackground(), const [
      SpaceBody(
        name: 'a-server-with-a-name-that-goes-on-and-on',
        tone: '',
        live: true,
        focused: true,
      ),
      SpaceBody(name: '東京', tone: '', live: true),
    ]);
    final List<String> rows = layer.rowsAt(0);
    expect(rows.map(Ansi.visibleLength).toSet(), {140});
    expect(
      labelsIn(rows).map((label) => label.name),
      containsAll(['a-server-with-a-name-that-g\u2026', '??']),
    );
  });

  test('names keep clear of text already in the open area', () {
    const String title = 'Selected';
    final NebulaLayer layer = NebulaLayer(
      [
        for (int y = 0; y < 14; y++)
          '${' ' * 36}${y.isEven ? title : ' ' * title.length}${' ' * 36}',
      ],
      80,
      theme,
      openTop: 0,
      openBottom: 14,
      space: SpaceBackground()..scene = SpaceScene.orbit,
      bodies: servers(8, focus: 0),
    );
    for (int tick = 0; tick < 600; tick += 10) {
      final List<String> rows = layer.rowsAt(tick).map(Ansi.strip).toList();
      for (int y = 0; y < 14; y += 2) {
        expect(rows[y].substring(34, 46), '  $title  ');
      }
    }
  });

  test('a new reading changes the speed of a planet, not its place', () {
    final SpaceBackground space = SpaceBackground();
    Label focused(double load, int tick) => labelsIn(
      fleet(space, servers(1, focus: 0, load: load)).rowsAt(tick),
    ).singleWhere((label) => label.name == 'server-0');

    Label last = focused(0.1, 1000);
    int moved = 0;
    for (int tick = 1002; tick < 1200; tick += 2) {
      final Label next = focused(tick % 60 / 60, tick);
      final int step = (next.column - last.column).abs();
      // Names step with their planet, or hop to its other side now and then.
      if (step > 2 || (next.row - last.row).abs() > 1) moved++;
      last = next;
    }
    expect(moved, lessThan(3));
  });

  test('a busy server goes round faster than an idle one', () {
    int travelled(double load) {
      final SpaceBackground space = SpaceBackground();
      final NebulaLayer layer = fleet(space, [
        SpaceBody(
          name: 'only',
          tone: '',
          live: true,
          focused: true,
          load: load,
        ),
      ]);
      final Set<(int, int)> places = {
        for (int tick = 0; tick < 200; tick += 2)
          for (final Label label in labelsIn(layer.rowsAt(tick)))
            (label.column, label.row),
      };
      return places.length;
    }

    expect(travelled(1), greaterThan(travelled(0) * 2));
  });
}
