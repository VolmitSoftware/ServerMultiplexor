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

  test('a dialog over a transparent page leaves the page bare', () async {
    final MonitorTheme clear = theme.withTransparency(true);
    final List<String> rows = modalSurface(
      base: List<String>.filled(9, 'page'),
      card: <String>['UPDATE'],
      columns: 40,
      lines: 9,
      theme: clear,
    );
    expect(rows.join(), isNot(contains(theme.canvas)));
    expect(rows[4], contains(theme.panel));
    await PromptLayer.over(<String>['page'], () async {
      expect(PromptLayer.current!.theme.transparent, isTrue);
    }, theme: clear);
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

  test('only a press beside the card is outside it', () {
    final PromptDialog dialog = PromptDialog(<String>[], <String>[])
      ..top = 4
      ..height = 10
      ..left = 8
      ..width = 40;
    expect(dialog.outside(5, 8), isTrue);
    expect(dialog.outside(5, 9), isFalse);
    expect(dialog.outside(14, 48), isFalse);
    expect(dialog.outside(14, 49), isTrue);
    expect(dialog.outside(15, 20), isTrue);
  });
}
