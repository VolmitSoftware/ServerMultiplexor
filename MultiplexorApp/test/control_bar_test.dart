import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/button.dart';
import 'package:multiplexor/utils/terminal/control_bar.dart';
import 'package:multiplexor/utils/terminal/modal_surface.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

final MonitorTheme _rich = MonitorTheme.detect(
  env: <String, String>{'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

List<ButtonRowRender> _place({
  int width = 100,
  bool tall = true,
  bool live = true,
  MonitorTheme? theme,
  String label = '',
  String? hovered,
  String? pressed,
}) => layoutControls(
  left: <Control>[
    (
      ControlTone.go,
      ButtonSpec(id: 'start', label: 'Start', shortcut: 's', enabled: !live),
    ),
    (
      ControlTone.stop,
      ButtonSpec(id: 'stop', label: 'Stop 12', shortcut: 'S', enabled: live),
    ),
  ],
  right: const <Control>[
    (
      ControlTone.plain,
      ButtonSpec(id: 'more', label: 'More', shortcut: 'm', menu: true),
    ),
  ],
  width: width,
  theme: theme ?? _rich,
  tall: tall,
  label: label,
  hoveredId: hovered,
  pressedId: pressed,
);

void main() {
  test('the controls sit at both ends and every row is clickable', () {
    for (final int width in <int>[32, 48, 80, 160]) {
      final List<ButtonRowRender> rows = _place(width: width);
      expect(rows, hasLength(3));
      for (final ButtonRowRender row in rows) {
        expect(Ansi.visibleLength(row.row), width, reason: '$width');
        expect(row.spans.map((ButtonSpan span) => span.id), <String>[
          'stop',
          'more',
        ]);
        expect(row.spans.last.colEnd, width);
      }
      final String text = Ansi.strip(rows[1].row);
      for (final (String id, String label) in <(String, String)>[
        ('stop', 'Stop'),
        ('more', 'More ▾'),
      ]) {
        final ButtonSpan span = rows[1].spans.firstWhere(
          (ButtonSpan span) => span.id == id,
        );
        expect(text.substring(span.colStart, span.colEnd), contains(label));
      }
    }
  });

  test('a control keeps its place when it cannot act', () {
    String text(bool live) => Ansi.strip(_place(live: live)[1].row);
    expect(text(true), text(false));
    expect(_place(live: true)[1].row, isNot(_place(live: false)[1].row));
  });

  test('the color says what a control does', () {
    final String row = _place()[1].row;
    final String stop = _rich.controlFill(ControlTone.stop).background;
    final String go = _rich.controlFill(ControlTone.go).background;
    expect(row, contains(stop));
    expect(row, isNot(contains(go)));
    expect(_place(live: false)[1].row, contains(go));
    expect(_place(live: false)[1].row, isNot(contains(stop)));
  });

  test('the pointer and a press recolor a control and move nothing', () {
    final List<ButtonRowRender> still = _place();
    for (final List<ButtonRowRender> lit in <List<ButtonRowRender>>[
      _place(hovered: 'stop'),
      _place(pressed: 'stop'),
    ]) {
      for (int row = 0; row < 3; row++) {
        expect(lit[row].row, isNot(still[row].row));
        expect(Ansi.strip(lit[row].row), Ansi.strip(still[row].row));
      }
    }
  });

  test('a short bar gives up its keys, then its counts', () {
    String text(int width) => Ansi.strip(_place(width: width)[1].row);
    expect(text(80), contains('S  Stop 12'));
    expect(text(26), contains('Stop 12'));
    expect(text(26), isNot(contains('S  Stop')));
    expect(text(23), contains('Stop'));
    expect(text(23), isNot(contains('12')));
  });

  test('the label follows the left controls when it has room', () {
    expect(
      Ansi.strip(_place(label: '3 checked')[1].row),
      contains(RegExp(r'Stop 12 +3 checked +m')),
    );
    expect(
      Ansi.strip(_place(label: '3 checked', width: 40)[1].row),
      isNot(contains('checked')),
    );
  });

  test('a terminal without color gets bracketed controls', () {
    final List<ButtonRowRender> rows = _place(
      theme: MonitorTheme.plainAscii(),
      tall: false,
    );
    expect(rows.single.row, startsWith('['));
    expect(rows.single.row, contains(RegExp(r'\[ +S  Stop 12 +\]')));
    expect(rows.single.row.codeUnits, everyElement(inInclusiveRange(32, 126)));
  });

  test('a dialog over the page leaves no edges of the controls behind', () {
    final List<String> rows = modalSurface(
      base: <String>[
        for (final ButtonRowRender row in _place(width: 80)) row.row,
      ],
      card: const <String>[],
      columns: 80,
      lines: 3,
      theme: _rich,
    ).map(Ansi.strip).toList();
    expect(rows[1], contains('Stop'));
    expect(rows[0].trim(), isEmpty);
    expect(rows[2].trim(), isEmpty);
  });
}
