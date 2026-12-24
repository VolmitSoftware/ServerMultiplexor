import 'dart:collection';

import 'package:multiplexor/utils/prompt/line_editor.dart';
import 'package:multiplexor/utils/prompt/line_input.dart';
import 'package:multiplexor/utils/prompt/menu.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:test/test.dart';

String read(List<TermEvent> events) {
  final Queue<TermEvent> pending = Queue<TermEvent>.of(events);
  return readPromptLine(
    readEvent: pending.removeFirst,
    redraw: (LineEditor _, String? _) {},
  );
}

List<TermEvent> text(String value) => <TermEvent>[
  for (final int rune in value.runes)
    TermEvent(TermEventKind.char, char: String.fromCharCode(rune)),
];

void main() {
  const TermEvent enter = TermEvent(TermEventKind.enter);
  const TermEvent escape = TermEvent(TermEventKind.escape);

  test('Escape cancels empty and partially completed required fields', () {
    for (final String value in <String>['', 'panel.example.test', 'secret']) {
      expect(
        () => read(<TermEvent>[...text(value), escape]),
        throwsA(isA<PromptBackNavigation>()),
      );
    }
  });

  test('a single Escape cancels without a cursor position response', () {
    final TermEventParser parser = TermEventParser();
    expect(parser.add(0x1b), isEmpty);
    expect(
      () => read(<TermEvent>[parser.timeout()!]),
      throwsA(isA<PromptBackNavigation>()),
    );
  });

  test('accepts blank defaults and full pasted values', () {
    expect(read(<TermEvent>[enter]), isEmpty);
    final String value = 'https://panel.example.test/${'a' * 500}';
    expect(read(<TermEvent>[...text(value), enter]), value);
  });

  test('supports edits, home/end and delete without submitting', () {
    expect(
      read(<TermEvent>[
        ...text('ab'),
        const TermEvent(TermEventKind.arrowLeft),
        ...text('X'),
        const TermEvent(TermEventKind.delete),
        const TermEvent(TermEventKind.home),
        const TermEvent(TermEventKind.delete),
        const TermEvent(TermEventKind.end),
        ...text('Z'),
        const TermEvent(TermEventKind.backspace),
        enter,
      ]),
      'X',
    );
  });

  test('deleting a Unicode character leaves valid text', () {
    expect(
      read(<TermEvent>[
        ...text('test𝒙'),
        const TermEvent(TermEventKind.backspace),
        enter,
      ]),
      'test',
    );
  });

  test('mouse and cursor reports do not contaminate input', () {
    expect(
      read(<TermEvent>[
        ...text('abc'),
        const TermEvent(TermEventKind.cursorReport, row: 1, col: 4),
        const TermEvent(TermEventKind.mouseDown),
        const TermEvent(TermEventKind.mouseUp),
        const TermEvent(TermEventKind.wheelDown),
        enter,
      ]),
      'abc',
    );
  });

  test('Ctrl-C cancels like Escape', () {
    expect(
      () => read(<TermEvent>[
        ...text('secret'),
        const TermEvent(TermEventKind.ctrlC),
      ]),
      throwsA(isA<PromptBackNavigation>()),
    );
  });

  test('a rejected line keeps its text and drops the error on an edit', () {
    final Queue<TermEvent> pending = Queue<TermEvent>.of(<TermEvent>[
      enter,
      ...text('0'),
      enter,
    ]);
    final List<(String, String?)> drawn = <(String, String?)>[];
    final String value = readPromptLine(
      initial: '2556',
      validate: (String line) => line.length == 5 ? null : 'Use 5 digits',
      readEvent: pending.removeFirst,
      redraw: (LineEditor line, String? error) => drawn.add((line.text, error)),
    );
    expect(value, '25560');
    expect(drawn, <(String, String?)>[
      ('2556', null),
      ('2556', 'Use 5 digits'),
      ('25560', null),
    ]);
  });

  group('word moves', () {
    const TermEvent wordLeft = TermEvent(TermEventKind.arrowLeft, alt: true);
    const TermEvent wordRight = TermEvent(TermEventKind.arrowRight, alt: true);
    const TermEvent wordDelete = TermEvent(TermEventKind.backspace, alt: true);

    test('Alt+Left jumps to the start of the previous word', () {
      expect(
        read(<TermEvent>[
          ...text('play.example.net 25565'),
          wordLeft,
          wordLeft,
          ...text('X'),
          enter,
        ]),
        'play.example.Xnet 25565',
      );
    });

    test('Alt+Right jumps past the end of the next word', () {
      expect(
        read(<TermEvent>[
          ...text('one two'),
          const TermEvent(TermEventKind.home),
          wordRight,
          ...text('!'),
          enter,
        ]),
        'one! two',
      );
    });

    test('Alt+Backspace deletes the previous word', () {
      expect(
        read(<TermEvent>[...text('say hello there'), wordDelete, enter]),
        'say hello ',
      );
    });

    test(
      'Option+Left from the raw ESC b bytes edits instead of cancelling',
      () {
        final TermEventParser parser = TermEventParser();
        final List<TermEvent> events = <TermEvent>[
          ...text('ab cd'),
          for (final int byte in '\x1Bb'.codeUnits) ...parser.add(byte),
          ...text('X'),
          enter,
        ];
        expect(read(events), 'ab Xcd');
      },
    );
  });

  test('a combining mark joins the character before it', () {
    final List<List<String>> drawn = <List<String>>[];
    final Queue<TermEvent> pending = Queue<TermEvent>.of(<TermEvent>[
      ...text('Jose\u0301'),
      const TermEvent(TermEventKind.backspace),
      enter,
    ]);
    final String value = readPromptLine(
      readEvent: pending.removeFirst,
      redraw: (LineEditor line, String? _) =>
          drawn.add(List<String>.of(line.characters)),
    );
    expect(drawn[5], <String>['J', 'o', 's', 'e\u0301']);
    expect(value, 'Jos');
  });

  group('promptFieldView', () {
    test('scrolls wide text by columns and keeps the caret on screen', () {
      final List<String> characters = <String>['玩', '家', '加', '入'];
      final ({String text, int back}) end = promptFieldView(
        characters,
        cursor: 4,
        width: 5,
      );
      expect(end.text, '加入');
      expect(end.back, 0);
      final ({String text, int back}) start = promptFieldView(
        characters,
        cursor: 0,
        width: 5,
      );
      expect(start.text, '玩家');
      expect(start.back, 4);
    });

    test('masks one star per character', () {
      final ({String text, int back}) view = promptFieldView(
        <String>['a', '玩', 'b'],
        cursor: 1,
        width: 10,
        masked: true,
      );
      expect(view.text, '***');
      expect(view.back, 2);
    });

    test('fits ascii exactly as before', () {
      final List<String> characters = 'abcdefghij'.split('');
      final ({String text, int back}) view = promptFieldView(
        characters,
        cursor: 10,
        width: 4,
      );
      expect(view.text, 'hij');
      expect(view.back, 0);
      final ({String text, int back}) middle = promptFieldView(
        characters,
        cursor: 2,
        width: 4,
      );
      expect(middle.text, 'abcd');
      expect(middle.back, 2);
    });
  });
}
