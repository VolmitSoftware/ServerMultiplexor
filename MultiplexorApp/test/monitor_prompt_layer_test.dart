import 'package:multiplexor/utils/prompt/menu.dart';
import 'package:multiplexor/utils/prompt/prompt_layer.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/modal_surface.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

void main() {
  final theme = MonitorTheme.detect(
    env: {'LANG': 'en_US.UTF-8', 'COLORTERM': 'truecolor'},
    isTty: true,
  );

  test('submenus restore the owning workspace even when escaped', () async {
    expect(PromptLayer.current, isNull);
    await PromptLayer.over(['dashboard'], () async {
      final layer = PromptLayer.current;
      await expectLater(
        PromptLayer.over(['projects'], () async {
          await Future<void>.delayed(Duration.zero);
          expect(PromptLayer.current!.base.single, 'projects');
          throw const PromptBackNavigation();
        }),
        throwsA(isA<PromptBackNavigation>()),
      );
      expect(PromptLayer.current, same(layer));
    });
    expect(PromptLayer.current, isNull);
  });

  test('dimmed workspace preserves display width across wide glyphs', () {
    for (final columns in [30, 31, 48, 65, 120]) {
      final frame = modalSurface(
        base: List.filled(13, theme.paint('界' * 60, theme.accent)),
        card: ['UPDATE'],
        columns: columns,
        lines: 13,
        theme: theme,
      );
      expect(frame, hasLength(13));
      expect(frame.map(Ansi.visibleLength), everyElement(columns));
      expect(frame[6], contains(Ansi.fgRgb(63, 78, 90)));
      expect(Ansi.strip(frame[6]), contains(' UPDATE '));
      expect(Ansi.strip(frame[5]), contains(' ' * 8));
    }
  });

  test(
    'review notes wrap without dropping a wide glyph or color escapes leaking',
    () {
      final message = '${'a' * 21}界${'b' * 10}';
      final wrapped = PromptDialog([], [
        theme.paint(message, theme.warn),
      ]).notes(30);
      expect(wrapped.join(), message);
      expect(
        wrapped.map(Ansi.visibleLength),
        everyElement(lessThanOrEqualTo(22)),
      );
    },
  );

  test('all three rows of a choice are clickable after padding and notes', () {
    const entries = [MenuEntry('Upstream'), MenuEntry('Offline')];
    final card = renderMenuRows(
      entries,
      selected: 1,
      title: 'Update sources',
      hint: 'Enter  Select     Esc  Back',
      footer: null,
      columns: 77,
      theme: theme,
      modalNotes: ['Review'],
      padding: 1,
      itemHeight: 3,
    );
    final frame = modalSurface(
      base: [],
      card: card,
      columns: 80,
      lines: 24,
      theme: theme,
    );
    final top = (24 - card.length) ~/ 2;
    final dialog = PromptDialog([], [])
      ..top = top
      ..height = card.length
      ..width = Ansi.visibleLength(card.first)
      ..left = (80 - Ansi.visibleLength(card.first)) ~/ 2;
    expect(dialog.outside(top + 1, dialog.left), isTrue);
    expect(dialog.outside(top + 1, dialog.left + 1), isFalse);
    expect(dialog.outside(top + card.length + 1, 40), isTrue);
    for (var i = 0; i < entries.length; i++) {
      final middle =
          frame.indexWhere((line) => line.contains(entries[i].label)) + 1;
      for (final row in [middle - 1, middle, middle + 1]) {
        expect(
          menuEntryAtRow(
            row: row,
            frameTop: top + 3,
            window: const MenuWindow.all(2),
            entries: entries,
            itemHeight: 3,
          ),
          i,
        );
      }
    }
  });

  test('scrolled popup keeps the highlighted item above the footer', () {
    final entries = List.generate(40, (i) => MenuEntry('Option $i'));
    for (final i in [0, 20, 39]) {
      final window = menuWindow(
        entryCount: 40,
        slots: 6,
        selected: i,
        previousStart: 0,
      );
      final card = renderMenuRows(
        entries,
        selected: i,
        title: 'Options',
        hint: 'Esc back',
        footer: null,
        columns: 45,
        theme: theme,
        window: window,
        modalNotes: const [],
      );
      expect(card, hasLength(9));
      final index = card.indexWhere(
        (line) => Ansi.strip(line).contains('Option $i '),
      );
      expect(index, inInclusiveRange(1, 6));
      expect(menuEntryAtRow(row: index + 1, frameTop: 1, window: window), i);
    }
  });
}
