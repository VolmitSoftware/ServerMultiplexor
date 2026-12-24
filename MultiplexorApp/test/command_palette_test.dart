import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/command_palette.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

void main() {
  const commands = [
    PaletteEntry('list', 'Show server list', 'h'),
    PaletteEntry('create', 'New server', 'n'),
    PaletteEntry('projects', 'Projects', 'p'),
  ];
  List<String> draw(CommandPalette menu, {int w = 56, int h = 18}) =>
      menu.render(List.filled(h, 'dashboard'), w, h, MonitorTheme.plain());
  test('Ctrl+K is distinct from a printable K or a tab', () {
    final parser = TermEventParser();
    expect(parser.add(11).single.kind, TermEventKind.ctrlK);
    expect(parser.add(75).single.char, 'K');
    expect(parser.add(9).single.kind, TermEventKind.tab);
  });

  test(
    'search ignores case, handles multiple words and never dispatches a miss',
    () {
      final menu = CommandPalette(commands);
      for (final c in 'serv NEWx'.split('')) {
        menu.handle(TermEvent(TermEventKind.char, char: c));
      }
      expect(draw(menu).join(), contains('No matches'));
      expect(menu.handle(const TermEvent(TermEventKind.enter)), isNull);
      expect(menu.closed, isFalse);
      menu.handle(const TermEvent(TermEventKind.backspace));
      final text = draw(menu).join();
      expect(text, contains('New server'));
      expect(text, isNot(contains('Projects')));
      expect(menu.handle(const TermEvent(TermEventKind.enter)), 'create');
      expect(menu.closed, isTrue);
    },
  );

  test('Start never matches Restart on a running server', () {
    for (final running in [true, false]) {
      final menu = CommandPalette([
        if (running)
          const PaletteEntry('restart', 'Restart')
        else
          const PaletteEntry('start', 'Start'),
      ]);
      draw(menu);
      for (final c in 'start'.split('')) {
        menu.handle(TermEvent(TermEventKind.char, char: c));
        draw(menu);
      }
      expect(
        menu.handle(const TermEvent(TermEventKind.enter)),
        running ? isNull : 'start',
      );
    }
  });

  test('a name can be typed the way it is written', () {
    for (final String query in <String>[
      'iris-caves',
      'iris-caves-paper-26',
      'paper-26.4',
      'iris / caves',
    ]) {
      final CommandPalette menu = CommandPalette(const <PaletteEntry>[
        PaletteEntry('other', 'iris-loot-spigot-26-3'),
        PaletteEntry('caves', 'iris-caves-paper-26.4'),
      ]);
      for (final String c in query.split('')) {
        menu.handle(TermEvent(TermEventKind.char, char: c));
      }
      expect(
        menu.handle(const TermEvent(TermEventKind.enter)),
        'caves',
        reason: query,
      );
    }
  });

  test('Enter runs what was typed even before a frame was drawn', () {
    final CommandPalette menu = CommandPalette(commands);
    draw(menu);
    for (final String c in 'proj'.split('')) {
      menu.handle(TermEvent(TermEventKind.char, char: c));
    }
    expect(menu.handle(const TermEvent(TermEventKind.enter)), 'projects');
  });

  test('shortcut reference only reads and Escape consumes one layer', () {
    final help = CommandPalette(commands, reference: true);
    draw(help);
    expect(help.handle(const TermEvent(TermEventKind.enter)), isNull);
    expect(help.closed, isFalse);
    help.handle(const TermEvent(TermEventKind.escape));
    expect(help.closed, isTrue);
  });

  test('a click on the bottom visible result stays on the same command', () {
    final menu = CommandPalette([
      for (int i = 0; i < 30; i++) PaletteEntry('$i', 'Task $i'),
    ]);
    final rows = draw(menu);
    final y = rows.indexWhere((line) => line.contains('Task 11')) + 1;
    expect(y, greaterThan(0));
    menu.handle(TermEvent(TermEventKind.mouseDown, row: y, col: 10));
    expect(draw(menu)[y - 1], contains('Task 11'));
    expect(
      menu.handle(TermEvent(TermEventKind.mouseUp, row: y, col: 10)),
      '11',
    );
  });

  test(
    'narrow cards keep the frame bounds and expose long errors with scrolling',
    () {
      final error = CommandPalette.text(
        title: 'Error',
        lines: <PaletteLine>[
          (text: '${'Long message   ' * 30}End.', failed: true),
        ],
      );
      for (final (w, h) in [(80, 24), (56, 18), (24, 5), (16, 4)]) {
        final rows = draw(error, w: w, h: h);
        expect(rows, hasLength(h));
        expect(rows.map(Ansi.visibleLength), everyElement(w));
      }
      error.handle(const TermEvent(TermEventKind.end));
      expect(draw(error, w: 24, h: 6).join(), contains('End.'));
    },
  );

  group('tabs and chips', () {
    const List<PaletteEntry> grouped = <PaletteEntry>[
      PaletteEntry('stop', 'Stop', 'S', 'Server'),
      PaletteEntry('logs', 'Open logs', '', 'Server'),
      PaletteEntry('new', 'New server', 'n', 'Workspace'),
    ];
    String? click(CommandPalette menu, List<String> rows, String text) {
      final int row = rows.indexWhere((String line) => line.contains(text));
      expect(row, isNonNegative, reason: '$text\n${rows.join('\n')}');
      final int col = rows[row].indexOf(text) + 1;
      menu.handle(TermEvent(TermEventKind.mouseDown, row: row + 1, col: col));
      return menu.handle(
        TermEvent(TermEventKind.mouseUp, row: row + 1, col: col),
      );
    }

    test('Tab and Shift+Tab walk the groups', () {
      final CommandPalette menu = CommandPalette(grouped);
      expect(draw(menu).join('\n'), contains('[All]'));
      menu.handle(const TermEvent(TermEventKind.tab));
      String text = draw(menu).join('\n');
      expect(text, contains('[Server]'));
      expect(text, contains('Open logs'));
      expect(text, isNot(contains('New server')));
      menu.handle(const TermEvent(TermEventKind.tab, shift: true));
      menu.handle(const TermEvent(TermEventKind.tab, shift: true));
      text = draw(menu).join('\n');
      expect(text, contains('[Workspace]'));
      expect(menu.handle(const TermEvent(TermEventKind.enter)), 'new');
    });

    test('a click on a tab shows its group without closing', () {
      final CommandPalette menu = CommandPalette(grouped);
      expect(click(menu, draw(menu), 'Workspace'), isNull);
      expect(menu.closed, isFalse);
      expect(draw(menu).join('\n'), isNot(contains('Open logs')));
    });

    test('the chips run the selected row and leave', () {
      final CommandPalette menu = CommandPalette(grouped);
      expect(click(menu, draw(menu), 'Enter Run'), 'stop');
      expect(menu.closed, isTrue);
      final CommandPalette other = CommandPalette(grouped);
      expect(click(other, draw(other), 'Esc Back'), isNull);
      expect(other.closed, isTrue);
      final CommandPalette help = CommandPalette(grouped, reference: true);
      expect(draw(help).join(), isNot(contains('Enter Run')));
    });

    test('a short card keeps every group reachable without tabs', () {
      final CommandPalette menu = CommandPalette(grouped);
      menu.handle(const TermEvent(TermEventKind.tab));
      final String text = draw(menu, h: 10).join('\n');
      expect(text, isNot(contains('[All]')), reason: text);
      expect(text, contains('New server'));
    });

    test('only what the pointer lights counts as pointed', () {
      final CommandPalette menu = CommandPalette(grouped);
      final List<String> rows = draw(menu);
      final (int, String?) before = menu.pointed;
      menu.handle(const TermEvent(TermEventKind.mouseMove, row: 1, col: 1));
      expect(menu.pointed, before);
      final int row = rows.indexWhere((String r) => r.contains('Esc Back'));
      menu.handle(
        TermEvent(
          TermEventKind.mouseMove,
          row: row + 1,
          col: rows[row].indexOf('Back') + 1,
        ),
      );
      expect(menu.pointed, isNot(before));
    });
  });
}
