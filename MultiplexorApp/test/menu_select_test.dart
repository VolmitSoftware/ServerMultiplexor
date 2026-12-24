import 'package:multiplexor/utils/user_prompt.dart';
import 'package:test/test.dart';

import 'support/scripted_terminal.dart';

List<MenuEntry<String>> tuning() => <MenuEntry<String>>[
  const MenuEntry<String>.separator('build'),
  const MenuEntry<String>('Build server jar', value: 'jar', shortcut: 'b'),
  const MenuEntry<String>('Show build cache', value: 'cache'),
  const MenuEntry<String>.separator('jvm'),
  const MenuEntry<String>('Heap size', value: 'heap', shortcut: 'h'),
  const MenuEntry<String>('Flag profile', value: 'flags'),
];

List<MenuEntry<String>> branches({bool back = false}) => <MenuEntry<String>>[
  for (int i = 1; i < 13; i++)
    MenuEntry<String>('branch $i', value: '$i', detail: 'a${i}f0'),
  if (back) const MenuEntry<String>('Back', value: 'back', shortcut: 'q'),
];

void main() {
  Future<String> pick(
    List<MenuEntry<String>> entries,
    List<String> keys, {
    int initialIndex = 0,
  }) => ScriptedTerminal(keys).run(
    () => menuSelect<String>('Pick one', entries, initialIndex: initialIndex),
  );

  /// The 1-based cell of [text] in the menu as it opens.
  Future<(int, int)> cell(List<MenuEntry<String>> entries, String text) async {
    final ScriptedTerminal probe = ScriptedTerminal(<String>[Keys.escape]);
    await expectLater(
      probe.run(() => menuSelect<String>('Pick one', entries)),
      throwsA(isA<PromptBackNavigation>()),
    );
    return probe.find(text);
  }

  Future<String> click(List<MenuEntry<String>> entries, String text) async {
    final (int row, int column) = await cell(entries, text);
    return Keys.click(row, column);
  }

  Future<String> move(List<MenuEntry<String>> entries, String text) async {
    final (int row, int column) = await cell(entries, text);
    return Keys.move(row, column);
  }

  group('chips', () {
    test('Select takes the marked entry', () async {
      expect(
        await pick(tuning(), <String>[
          Keys.down,
          await click(tuning(), 'Enter Select'),
        ]),
        'cache',
      );
    });

    test('Back leaves the menu', () async {
      final String back = await click(tuning(), 'Esc Back');
      await expectLater(
        pick(tuning(), <String>[back]),
        throwsA(isA<PromptBackNavigation>()),
      );
    });

    test('a press dragged off a chip does nothing', () async {
      final (int row, int column) = await cell(tuning(), 'Esc Back');
      expect(
        await pick(tuning(), <String>[
          '\x1b[<0;$column;${row}M',
          '\x1b[<0;${column - 12};${row}m',
          Keys.enter,
        ]),
        'jar',
      );
    });
  });

  group('pointer', () {
    test('marks the entry it is over', () async {
      expect(
        await pick(tuning(), <String>[
          await move(tuning(), 'Show build cache'),
          Keys.enter,
        ]),
        'cache',
      );
    });

    test('hovering a chip leaves the marked entry alone', () async {
      expect(
        await pick(tuning(), <String>[
          Keys.down,
          await move(tuning(), 'Esc Back'),
          Keys.enter,
        ]),
        'cache',
      );
    });

    test('moving within one entry draws nothing', () async {
      final (int row, int column) = await cell(tuning(), 'Show build cache');
      Future<int> written(List<String> keys) async {
        final ScriptedTerminal terminal = ScriptedTerminal(keys);
        await terminal.run(() => menuSelect<String>('Pick one', tuning()));
        return terminal.frames;
      }

      final int once = await written(<String>[
        Keys.move(row, column),
        Keys.enter,
      ]);
      expect(
        await written(<String>[
          for (int i = 0; i < 6; i++) Keys.move(row, column + i),
          Keys.enter,
        ]),
        once,
      );
      expect(await written(<String>[Keys.enter]), once - 1);
    });

    test('a click outside the card goes back', () async {
      await expectLater(
        pick(tuning(), <String>[Keys.click(1, 1)]),
        throwsA(isA<PromptBackNavigation>()),
      );
    });
  });

  group('tabs', () {
    test('switch with the arrows, Tab and Shift+Tab', () async {
      for (final List<String> keys in <List<String>>[
        <String>[Keys.right],
        <String>[Keys.left],
        <String>[Keys.tab],
        <String>[Keys.shiftTab],
        <String>[Keys.tab, Keys.tab, Keys.tab],
      ]) {
        expect(await pick(tuning(), <String>[...keys, Keys.enter]), 'heap');
      }
    });

    test('switch with a click on the tab or its chip', () async {
      for (final String target in <String>['JVM', 'Tab Switch']) {
        expect(
          await pick(tuning(), <String>[
            await click(tuning(), target),
            Keys.down,
            Keys.enter,
          ]),
          'flags',
        );
      }
    });

    test('a shortcut reaches an entry of another tab', () async {
      expect(await pick(tuning(), <String>['h']), 'heap');
    });

    test('open on the initial entry', () async {
      expect(
        await pick(tuning(), <String>[Keys.enter], initialIndex: 5),
        'flags',
      );
    });
  });

  group('filter', () {
    test('typing starts it, digits included', () async {
      expect(await pick(branches(), <String>['1', '2', Keys.enter]), '12');
      expect(await pick(branches(), <String>['a7', Keys.enter]), '7');
    });

    test('a menu with shortcuts needs the slash first', () async {
      final List<MenuEntry<String>> entries = branches(back: true);
      expect(await pick(entries, <String>['4', Keys.enter]), '4');
      expect(await pick(entries, <String>['q']), 'back');
      expect(await pick(entries, <String>['/', '1', '1', Keys.enter]), '11');
      expect(await pick(entries, <String>['/', 'q', Keys.escape, 'q']), 'back');
    });

    test('Esc clears it before it goes back', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        '12',
        Keys.escape,
        Keys.escape,
      ]);
      await expectLater(
        terminal.run(() => menuSelect<String>('Pick one', branches())),
        throwsA(isA<PromptBackNavigation>()),
      );
      expect(terminal.finished, isTrue);
      expect(terminal.dialogs.last, contains('branch 1 '));
    });

    test('Backspace edits it', () async {
      expect(
        await pick(branches(), <String>['12', Keys.backspace, Keys.enter]),
        '1',
      );
    });

    test('Enter waits while nothing matches', () async {
      expect(
        await pick(branches(), <String>[
          '99',
          Keys.enter,
          Keys.backspace,
          Keys.enter,
        ]),
        '9',
      );
    });

    test('a click on the field opens it', () async {
      final List<MenuEntry<String>> entries = branches(back: true);
      expect(
        await pick(entries, <String>[
          await click(entries, 'Filter'),
          '8',
          Keys.enter,
        ]),
        '8',
      );
    });

    test('is not offered in a short menu', () async {
      expect(await pick(tuning(), <String>['/', '2', Keys.enter]), 'cache');
    });
  });

  test('Ctrl+L repaints and keeps the menu open', () async {
    final ScriptedTerminal terminal = ScriptedTerminal(<String>[
      Keys.down,
      '\x0c',
      Keys.enter,
    ]);
    expect(
      await terminal.run(() => menuSelect<String>('Pick one', tuning())),
      'cache',
    );
  });

  test('a capital R is a shortcut like any other', () async {
    expect(
      await pick(
        const <MenuEntry<String>>[
          MenuEntry<String>('Start', value: 'start'),
          MenuEntry<String>('Restart', value: 'restart', shortcut: 'r'),
        ],
        <String>['R'],
      ),
      'restart',
    );
  });
}
