import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/button.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

/// A theme resolved at truecolor depth, for tests that assert exact escape
/// sequences.
MonitorTheme _truecolor() => MonitorTheme.detect(
  env: <String, String>{'COLORTERM': 'truecolor'},
  isTty: true,
);

MonitorTheme _basic() => MonitorTheme.detect(
  env: <String, String>{'TERM': 'xterm', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

void main() {
  group('ButtonSpec', () {
    test('defaults danger to false and enabled to true', () {
      const ButtonSpec spec = ButtonSpec(id: 'a', label: 'OK');
      expect(spec.shortcut, isNull);
      expect(spec.danger, isFalse);
      expect(spec.enabled, isTrue);
    });

    test('stores every field', () {
      const ButtonSpec spec = ButtonSpec(
        id: 'kill',
        label: 'KILL',
        shortcut: 'x',
        danger: true,
        enabled: false,
      );
      expect(spec.id, 'kill');
      expect(spec.label, 'KILL');
      expect(spec.shortcut, 'x');
      expect(spec.danger, isTrue);
      expect(spec.enabled, isFalse);
    });
  });

  group('ButtonSpan', () {
    test('stores id and column range', () {
      const ButtonSpan span = ButtonSpan(id: 'a', colStart: 1, colEnd: 5);
      expect(span.id, 'a');
      expect(span.colStart, 1);
      expect(span.colEnd, 5);
    });
  });

  group('renderChip', () {
    const ButtonSpec stop = ButtonSpec(id: 'a', label: 'Stop', shortcut: 's');
    const ButtonSpec wipe = ButtonSpec(id: 'b', label: 'Wipe', danger: true);

    test('takes the same columns in every state and theme', () {
      for (final MonitorTheme theme in <MonitorTheme>[
        _truecolor(),
        _basic(),
        MonitorTheme.plain(),
      ]) {
        for (final ButtonState state in ButtonState.values) {
          for (final bool primary in <bool>[false, true]) {
            final String chip = renderChip(
              stop,
              theme,
              state: state,
              primary: primary,
            );
            expect(Ansi.visibleLength(chip), chipWidth(stop, theme));
          }
        }
      }
    });

    test('is plain bracketed text without colour', () {
      for (final ButtonState state in ButtonState.values) {
        expect(
          renderChip(stop, MonitorTheme.plain(), state: state),
          '[s Stop]',
        );
      }
    });

    test('paints the key in the accent and the label on a fill', () {
      final MonitorTheme theme = _truecolor();
      final String chip = renderChip(stop, theme);
      expect(chip, startsWith(theme.alternateRow));
      expect(chip, contains('${theme.accent}s '));
      expect(chip, contains('${theme.text}Stop'));
    });

    test('a hovered chip moves to the selection fill and turns bold', () {
      final MonitorTheme theme = _truecolor();
      final String chip = renderChip(stop, theme, state: ButtonState.hover);
      expect(chip, startsWith(theme.selectionBar));
      expect(chip, contains('${theme.bold}${theme.textStrong}Stop'));
    });

    test('danger keeps its colour until pressed', () {
      final MonitorTheme theme = _truecolor();
      expect(renderChip(wipe, theme), contains('${theme.danger}Wipe'));
      expect(
        renderChip(wipe, theme, state: ButtonState.hover),
        contains('${theme.danger}Wipe'),
      );
      expect(
        renderChip(wipe, theme, state: ButtonState.pressed),
        isNot(contains(theme.danger)),
      );
    });

    test('a disabled chip keeps its place but fades', () {
      final MonitorTheme theme = _truecolor();
      final String chip = renderChip(stop, theme, state: ButtonState.disabled);
      expect(chip, contains('${theme.faint} s Stop '));
      expect(chip, isNot(contains(theme.accent)));
    });

    test('stays bracketed on a 16-colour terminal', () {
      expect(Ansi.strip(renderChip(stop, _basic())), '[s Stop]');
    });
  });

  group('layoutChips', () {
    const List<ButtonSpec> buttons = <ButtonSpec>[
      ButtonSpec(id: 'yes', label: 'Select', shortcut: 'Enter'),
      ButtonSpec(id: 'no', label: 'Back', shortcut: 'Esc'),
    ];

    test('brackets stand in for the fill without colour', () {
      final ButtonRowRender chips = layoutChips(
        buttons: buttons,
        width: 40,
        theme: MonitorTheme.plain(),
      );
      expect(chips.row, '[Enter Select] [Esc Back]');
      expect(chips.spans.map((ButtonSpan s) => (s.colStart, s.colEnd)), [
        (0, 14),
        (15, 25),
      ]);
    });

    test('a filled chip takes the same columns as a bracketed one', () {
      final ButtonRowRender chips = layoutChips(
        buttons: buttons,
        width: 40,
        theme: _truecolor(),
      );
      expect(Ansi.strip(chips.row), ' Enter Select   Esc Back ');
      expect(chips.row, contains(_truecolor().alternateRow));
    });

    test('the primary and the hovered chip stand out', () {
      final MonitorTheme theme = _truecolor();
      final String row = layoutChips(
        buttons: buttons,
        width: 40,
        theme: theme,
        primaryId: 'yes',
        hoveredId: 'no',
      ).row;
      expect(row, contains(theme.primaryButton));
      expect(row, contains(theme.selectionBar));
    });

    test('loses its keys before it loses a chip', () {
      final ButtonRowRender chips = layoutChips(
        buttons: buttons,
        width: 16,
        theme: MonitorTheme.plain(),
      );
      expect(chips.row, '[Select] [Back]');
      expect(
        layoutChips(
          buttons: buttons,
          width: 10,
          theme: MonitorTheme.plain(),
        ).row,
        '[Select]',
      );
    });

    test('a toggle shows its state and a dropdown its arrow', () {
      final String row = layoutChips(
        buttons: const <ButtonSpec>[
          ButtonSpec(id: 'a', label: 'Reuse', on: true),
          ButtonSpec(id: 'b', label: 'Tests', on: false),
          ButtonSpec(id: 'c', label: 'View', menu: true),
        ],
        width: 60,
        theme: MonitorTheme.plain(),
      ).row;
      final MonitorGlyphs glyphs = MonitorGlyphs.unicode;
      expect(
        row,
        '[${glyphs.bulletOn} Reuse] [${glyphs.bulletOff} Tests] '
        '[View ${glyphs.dropdown}]',
      );
    });

    test('a disabled chip is drawn but cannot be clicked', () {
      final ButtonRowRender chips = layoutChips(
        buttons: const <ButtonSpec>[
          ButtonSpec(id: 'a', label: 'Start', enabled: false),
        ],
        width: 20,
        theme: MonitorTheme.plain(),
      );
      expect(chips.row, '[Start]');
      expect(chips.spans, isEmpty);
    });
  });

  group('layoutHints', () {
    const List<KeyHint> hints = <KeyHint>[
      ('Esc', 'Back', 'back'),
      ('Ctrl+K', 'Commands', 'commands'),
      ('↑ ↓', 'Move', ''),
      ('q', 'Quit', 'quit'),
    ];

    test('puts a target on every hint that has an id', () {
      final ButtonRowRender hinted = layoutHints(
        hints: hints,
        width: 60,
        theme: MonitorTheme.plain(),
      );
      expect(hinted.row, '  Esc Back  Ctrl+K Commands  ↑ ↓ Move  q Quit');
      expect(
        <String, String>{
          for (final ButtonSpan span in hinted.spans)
            span.id: '${hinted.row} '.substring(span.colStart, span.colEnd),
        },
        <String, String>{
          'back': ' Esc Back ',
          'commands': ' Ctrl+K Commands ',
          'quit': ' q Quit ',
        },
      );
    });

    test('skips one that does not fit and keeps the shorter ones', () {
      expect(
        layoutHints(hints: hints, width: 18, theme: MonitorTheme.plain()).row,
        '  Esc Back  q Quit',
      );
    });

    test('the one under the pointer fills its target and moves nothing', () {
      final MonitorTheme theme = _truecolor();
      ButtonRowRender at(String? id) =>
          layoutHints(hints: hints, width: 60, theme: theme, hotId: id);
      expect(at('commands').row, isNot(at(null).row));
      expect(Ansi.strip(at('commands').row), Ansi.strip(at(null).row));
    });
  });

  group('layoutButtonRow', () {
    ButtonRowRender place(
      List<ButtonSpec> buttons, {
      int width = 30,
      int indent = 1,
      int gap = 1,
      bool showShortcuts = true,
    }) => layoutButtonRow(
      buttons: buttons,
      width: width,
      theme: MonitorTheme.plain(),
      indent: indent,
      gap: gap,
      showShortcuts: showShortcuts,
    );

    test('pads the row and moves the targets by the indent', () {
      final ButtonRowRender rendered = place(
        const <ButtonSpec>[
          ButtonSpec(id: 'a', label: 'A', shortcut: 'x'),
          ButtonSpec(id: 'b', label: 'B'),
        ],
        indent: 2,
        gap: 3,
      );
      expect(rendered.row, '  [x A]   [B]'.padRight(30));
      expect(
        rendered.spans.map((ButtonSpan s) => (s.id, s.colStart, s.colEnd)),
        <(String, int, int)>[('a', 2, 7), ('b', 10, 13)],
      );
    });

    test('leaves the keys out when asked to', () {
      final ButtonRowRender rendered = place(
        const <ButtonSpec>[ButtonSpec(id: 'a', label: 'START', shortcut: 's')],
        indent: 0,
        width: 7,
        showShortcuts: false,
      );
      expect(rendered.row, '[START]');
    });

    test('sizes the target of a wide label by its columns', () {
      final ButtonRowRender rendered = place(const <ButtonSpec>[
        ButtonSpec(id: 'start', label: '启动'),
        ButtonSpec(id: 'stop', label: 'Stop'),
      ], indent: 0);
      expect(rendered.row, startsWith('[启动] [Stop]'));
      expect(rendered.spans.first.colEnd, 6);
      expect(rendered.spans.last.colStart, 7);
    });

    test('is blank when nothing fits', () {
      final ButtonRowRender rendered = place(const <ButtonSpec>[
        ButtonSpec(id: 'a', label: 'RESTART'),
      ], width: 5);
      expect(rendered.row, ' ' * 5);
      expect(rendered.spans, isEmpty);
      expect(place(const <ButtonSpec>[], width: 10).row, ' ' * 10);
    });

    test('a press wins over a hover on the same button', () {
      final MonitorTheme theme = _truecolor();
      const ButtonSpec button = ButtonSpec(id: 'a', label: 'A');
      final String row = layoutButtonRow(
        buttons: const <ButtonSpec>[button],
        width: 30,
        theme: theme,
        hoveredId: 'a',
        pressedId: 'a',
      ).row;
      expect(
        row,
        contains(renderChip(button, theme, state: ButtonState.pressed)),
      );
    });
  });
}
