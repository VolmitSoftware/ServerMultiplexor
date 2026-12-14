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
      final error = CommandPalette.message('${'Long message   ' * 30}End.');
      for (final (w, h) in [(80, 24), (56, 18), (24, 5), (16, 4)]) {
        final rows = draw(error, w: w, h: h);
        expect(rows, hasLength(h));
        expect(rows.map(Ansi.visibleLength), everyElement(w));
      }
      error.handle(const TermEvent(TermEventKind.end));
      expect(draw(error, w: 24, h: 6).join(), contains('End.'));
    },
  );
}
