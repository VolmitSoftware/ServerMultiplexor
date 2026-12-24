import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/popup_menu.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

const int _columns = 60;
const int _lines = 20;

const List<PopupItem> _items = <PopupItem>[
  PopupItem(id: 'stop', label: 'Stop', key: 's'),
  PopupItem(id: 'start', label: 'Start', enabled: false, value: 'Running'),
  PopupItem.separator('Setup'),
  PopupItem(
    id: 'configure',
    label: 'Configure',
    children: <PopupItem>[
      PopupItem(id: 'port', label: 'Port', key: 'p', value: '25565'),
      PopupItem(id: 'motd', label: 'MOTD', key: 'd'),
    ],
  ),
  PopupItem.separator(),
  PopupItem(id: 'delete', label: 'Delete', key: 'x', danger: true),
];

PopupMenu _menu({
  List<PopupItem> items = _items,
  PopupAnchor anchor = (top: 2, bottom: 3, start: 4, end: 12),
  String? selected,
}) => PopupMenu(
  title: 'paper-1',
  items: items,
  anchor: anchor,
  selectedId: selected,
);

List<String> _draw(
  PopupMenu menu, {
  int columns = _columns,
  int lines = _lines,
}) => menu
    .render(
      List<String>.filled(lines, '.' * columns),
      columns,
      lines,
      MonitorTheme.plain(),
    )
    .map(Ansi.strip)
    .toList();

TermEvent _at(
  TermEventKind kind,
  List<String> rows,
  String text, {
  int button = 0,
}) {
  final int row = rows.indexWhere((String line) => line.contains(text));
  expect(row, isNonNegative, reason: '$text\n${rows.join('\n')}');
  return TermEvent(
    kind,
    row: row + 1,
    col: rows[row].indexOf(text) + 1,
    button: button,
  );
}

String? _click(PopupMenu menu, String text) {
  menu.handle(_at(TermEventKind.mouseDown, _draw(menu), text));
  return menu.handle(_at(TermEventKind.mouseUp, _draw(menu), text));
}

TermEvent _key(String char) => TermEvent(TermEventKind.char, char: char);
const TermEvent _down = TermEvent(TermEventKind.arrowDown);
const TermEvent _up = TermEvent(TermEventKind.arrowUp);
const TermEvent _right = TermEvent(TermEventKind.arrowRight);
const TermEvent _left = TermEvent(TermEventKind.arrowLeft);
const TermEvent _enter = TermEvent(TermEventKind.enter);
const TermEvent _escape = TermEvent(TermEventKind.escape);

void main() {
  group('placement', () {
    test('opens under its button without touching the rest of the screen', () {
      final List<String> rows = _draw(_menu());
      expect(rows[2], '.' * _columns);
      expect(rows[3], startsWith('....┌'));
      expect(rows[3], contains('paper-1'));
      expect(rows[3], endsWith('.'));
      for (final String row in rows) {
        expect(Ansi.visibleLength(row), _columns);
      }
    });

    test('opens above a button at the bottom of the screen', () {
      final List<String> rows = _draw(
        _menu(anchor: (top: 17, bottom: 20, start: 4, end: 12)),
      );
      expect(rows[17], '.' * _columns);
      expect(rows[16], contains('└'));
    });

    test('lines up with the right edge of a button near the border', () {
      final List<String> rows = _draw(
        _menu(anchor: (top: 0, bottom: 1, start: 50, end: 60)),
      );
      expect(rows[1], endsWith('┐'));
    });

    test('slides to the right edge when it fits on neither side', () {
      final List<String> rows = _draw(
        _menu(
          items: const <PopupItem>[
            PopupItem(id: 'wide', label: 'A row that is as wide as this one'),
          ],
          anchor: (top: 0, bottom: 1, start: 30, end: 31),
        ),
      );
      expect(rows[1], startsWith('.'));
      expect(rows[1], endsWith('┐'));
    });

    test('scrolls when the screen is shorter than the menu', () {
      final PopupMenu menu = _menu(
        items: <PopupItem>[
          for (int i = 0; i < 30; i++) PopupItem(id: '$i', label: 'Row $i'),
        ],
      );
      expect(_draw(menu, lines: 10).join(), contains('Row 0 '));
      menu.handle(const TermEvent(TermEventKind.end));
      final String text = _draw(menu, lines: 10).join('\n');
      expect(text, contains('Row 29'));
      expect(text, isNot(contains('Row 0 ')));
    });

    test('a screen too small for a frame still draws', () {
      for (final (int columns, int lines) in <(int, int)>[(8, 3), (3, 2)]) {
        final List<String> rows = _draw(
          _menu(),
          columns: columns,
          lines: lines,
        );
        expect(rows, hasLength(lines));
        for (final String row in rows) {
          expect(Ansi.visibleLength(row), columns);
        }
      }
    });
  });

  group('rows', () {
    test('show keys, values, reasons, headings and submenus', () {
      final String text = _draw(_menu()).join('\n');
      expect(text, matches(RegExp(r'Stop +s')));
      expect(text, matches(RegExp(r'Start +Running')));
      expect(text, contains('Setup'));
      expect(text, matches(RegExp(r'Configure +▸')));
    });

    test('mark the checked choice', () {
      final String text = _draw(
        _menu(
          items: const <PopupItem>[
            PopupItem(id: 'a', label: 'Name', checked: true),
            PopupItem(id: 'b', label: 'CPU', checked: false),
          ],
        ),
      ).join('\n');
      expect(text, contains('✓ Name'));
      expect(text, contains('  CPU'));
    });
  });

  group('keyboard', () {
    test('arrows skip headings and disabled rows, and wrap', () {
      final PopupMenu menu = _menu()..handle(_down);
      expect(menu.selectedId, 'configure');
      menu.handle(_down);
      expect(menu.selectedId, 'delete');
      menu.handle(_down);
      expect(menu.selectedId, 'stop');
      menu.handle(_up);
      expect(menu.selectedId, 'delete');
    });

    test('Enter runs the row and closes', () {
      final PopupMenu menu = _menu();
      expect(menu.handle(_enter), 'stop');
      expect(menu.closed, isTrue);
    });

    test('a shortcut runs its row, a disabled one does nothing', () {
      expect(_menu().handle(_key('x')), 'delete');
      final PopupMenu menu = _menu(
        items: const <PopupItem>[
          PopupItem(id: 'a', label: 'A', key: 'a', enabled: false),
          PopupItem(id: 'b', label: 'B', key: 'b'),
        ],
      );
      expect(menu.handle(_key('a')), isNull);
      expect(menu.closed, isFalse);
    });

    test('case decides between two shortcuts and is forgiven for one', () {
      PopupMenu menu() => _menu(
        items: const <PopupItem>[
          PopupItem(id: 'space', label: 'Space', key: 'v'),
          PopupItem(id: 'versions', label: 'Versions', key: 'V'),
          PopupItem(id: 'other', label: 'Other', key: 'o'),
        ],
      );
      expect(menu().handle(_key('V')), 'versions');
      expect(menu().handle(_key('v')), 'space');
      expect(menu().handle(_key('O')), 'other');
    });

    test('a shortcut inside a closed submenu still works', () {
      expect(_menu().handle(_key('p')), 'port');
    });

    test('Right opens a submenu, Left and Escape go back one level', () {
      final PopupMenu menu = _menu()..handle(_down);
      expect(menu.handle(_right), isNull);
      expect(menu.selectedId, 'port');
      expect(_draw(menu).join('\n'), contains('25565'));
      menu.handle(_left);
      expect(menu.selectedId, 'configure');
      menu
        ..handle(_enter)
        ..handle(_escape);
      expect(menu.closed, isFalse);
      menu.handle(_escape);
      expect(menu.closed, isTrue);
    });

    test('opens on the checked choice', () {
      final PopupMenu menu = _menu(
        items: const <PopupItem>[
          PopupItem(id: 'a', label: 'A', checked: false),
          PopupItem(id: 'b', label: 'B', checked: true),
        ],
      );
      expect(menu.selectedId, 'b');
    });
  });

  group('mouse', () {
    test('a click runs a row', () {
      final PopupMenu menu = _menu();
      expect(_click(menu, 'Delete'), 'delete');
      expect(menu.closed, isTrue);
    });

    test('the pointer moves the highlight', () {
      final PopupMenu menu = _menu();
      menu.handle(
        _at(TermEventKind.mouseMove, _draw(menu), 'Delete', button: 3),
      );
      expect(menu.selectedId, 'delete');
    });

    test('a click on a parent opens its submenu, then runs a child', () {
      final PopupMenu menu = _menu();
      expect(_click(menu, 'Configure'), isNull);
      expect(menu.closed, isFalse);
      expect(_click(menu, '25565'), 'port');
    });

    test('a click on a disabled row or heading keeps the menu open', () {
      final PopupMenu menu = _menu();
      expect(_click(menu, 'Running'), isNull);
      expect(_click(menu, 'Setup'), isNull);
      expect(menu.closed, isFalse);
    });

    test('a press outside closes', () {
      final PopupMenu menu = _menu();
      _draw(menu);
      menu.handle(const TermEvent(TermEventKind.mouseDown, row: 20, col: 60));
      expect(menu.closed, isTrue);
    });

    test('the release of the click that opened it is ignored', () {
      final PopupMenu menu = _menu();
      expect(
        menu.handle(_at(TermEventKind.mouseUp, _draw(menu), 'Stop')),
        isNull,
      );
      expect(menu.closed, isFalse);
    });
  });
}
