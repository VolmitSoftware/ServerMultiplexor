import 'package:multiplexor/utils/user_prompt.dart';
import 'package:test/test.dart';

import 'support/scripted_terminal.dart';

void main() {
  group('input', () {
    test('Enter accepts the initial value', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[Keys.enter]);
      expect(
        await terminal.run(() => Ui.input('Name', initialValue: 'paper')),
        'paper',
      );
      expect(terminal.text, isNot(contains('Default')));
    });

    test('the initial value is edited in place', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        Keys.backspace,
        '2',
        Keys.enter,
      ]);
      expect(
        await terminal.run(() => Ui.input('Name', initialValue: 'paper1')),
        'paper2',
      );
    });

    test('clearing the initial value answers with nothing', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        for (int i = 0; i < 'lobby'.length; i++) Keys.backspace,
        Keys.enter,
      ]);
      expect(
        await terminal.run(
          () => Ui.input('Description', initialValue: 'lobby'),
        ),
        isEmpty,
      );
    });

    test('a rejected answer stays in the field beside its error', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        'my serve',
        Keys.enter,
        'r',
        Keys.home,
        '_',
        Keys.enter,
        Keys.home,
        '\x1b[3~',
        Keys.enter,
      ]);
      final String value = await terminal.run(
        () => Ui.input(
          'Name',
          validator: (String text) => text == 'my server',
          validationMessage: 'Use the full name.',
        ),
      );
      expect(value, 'my server');
      expect(terminal.finished, isTrue);
      expect(terminal.text, contains('Use the full name.'));
    });
  });

  group('secret', () {
    test('a rejected secret can be corrected', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        '12',
        Keys.enter,
        '34',
        Keys.enter,
      ]);
      final String value = await terminal.run(
        () => Ui.secret(
          'PIN',
          validator: (String text) => text.length == 4,
          validationMessage: 'Use 4 digits.',
        ),
      );
      expect(value, '1234');
      expect(terminal.text, contains('Use 4 digits.'));
      expect(terminal.text, isNot(contains('1234')));
    });
  });

  group('checklist', () {
    Future<Set<int>> choose(
      ScriptedTerminal terminal, {
      Set<int> initiallySelected = const <int>{},
    }) => terminal.run(
      () => Ui.checklist('Types', <String>[
        'paper',
        'purpur',
        'folia',
      ], initiallySelected: initiallySelected),
    );

    test('Space toggles and Enter finishes from any row', () async {
      expect(
        await choose(
          ScriptedTerminal(<String>[
            ' ',
            Keys.down,
            ' ',
            Keys.down,
            Keys.enter,
          ]),
        ),
        <int>{0, 1},
      );
    });

    test('Enter alone keeps the initial selection', () async {
      expect(
        await choose(
          ScriptedTerminal(<String>[Keys.enter]),
          initiallySelected: <int>{2},
        ),
        <int>{2},
      );
    });

    test('a checks everything, then clears everything', () async {
      expect(await choose(ScriptedTerminal(<String>['a', Keys.enter])), <int>{
        0,
        1,
        2,
      });
      expect(
        await choose(ScriptedTerminal(<String>['a', 'a', Keys.enter])),
        isEmpty,
      );
    });

    test('notes stay on screen while rows are toggled', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        ' ',
        ' ',
        Keys.enter,
      ]);
      await terminal.run(() {
        Ui.note('26.3 only');
        return Ui.checklist('Types', <String>['paper']);
      });
      expect(terminal.dialogs, hasLength(1));
      expect(terminal.dialogs.single, contains('26.3 only'));
      expect(terminal.dialogs.single, contains('[ ] paper'));
    });

    test('clicks toggle rows, use the chips and finish', () async {
      final ScriptedTerminal probe = ScriptedTerminal(<String>[Keys.enter]);
      await choose(probe);
      String clickOn(String label) {
        final (int row, int column) = probe.find(label);
        return Keys.click(row, column);
      }

      expect(
        await choose(
          ScriptedTerminal(<String>[
            clickOn('] purpur'),
            clickOn('] folia'),
            clickOn('] purpur'),
            clickOn('Enter Done'),
          ]),
        ),
        <int>{2},
      );
      expect(
        await choose(
          ScriptedTerminal(<String>[
            clickOn('a All'),
            clickOn('] purpur'),
            clickOn('Space Toggle'),
            clickOn('Space Toggle'),
            clickOn('Enter Done'),
          ]),
        ),
        <int>{0, 2},
      );
    });

    test('a filter limits what Space and All reach', () async {
      final List<String> versions = <String>[
        for (int i = 1; i < 13; i++) 'paper $i',
        'folia',
      ];
      Future<Set<int>> filtered(List<String> keys) =>
          ScriptedTerminal(keys).run(() => Ui.checklist('Types', versions));
      expect(
        await filtered(<String>[
          '/',
          'fo',
          ' ',
          Keys.escape,
          Keys.home,
          ' ',
          Keys.enter,
        ]),
        <int>{0, 12},
      );
      final ScriptedTerminal probe = ScriptedTerminal(<String>[
        '/',
        '1',
        Keys.enter,
      ]);
      await probe.run(() => Ui.checklist('Types', versions));
      final (int row, int column) = probe.find(' All ');
      expect(
        await filtered(<String>[
          '/',
          '1',
          Keys.click(row, column + 1),
          Keys.enter,
        ]),
        <int>{0, 9, 10, 11},
      );
    });
  });

  group('branch', () {
    test('backing out of an answer opens the menu again', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        Keys.enter,
        Keys.escape,
        Keys.down,
        Keys.enter,
        '512M',
        Keys.enter,
      ]);
      final String result = await terminal.run(
        () => Ui.branch<int, String>(
          () => Ui.choose('Settings', <String>['Java', 'Heap']),
          (int choice) async => '$choice ${await Ui.input('Value')}',
        ),
      );
      expect(result, '1 512M');
      expect(terminal.finished, isTrue);
    });

    test('backing out of the menu leaves', () async {
      await expectLater(
        ScriptedTerminal(<String>[Keys.escape]).run(
          () => Ui.branch<int, int>(
            () => Ui.choose('Settings', <String>['Java']),
            (int choice) async => choice,
          ),
        ),
        throwsA(isA<PromptBackNavigation>()),
      );
    });
  });

  group('step', () {
    test('backing out of a prompt returns to the menu it came from', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        Keys.enter,
        Keys.escape,
        Keys.escape,
      ]);
      int menus = 0;
      await expectLater(
        terminal.run(() async {
          while (true) {
            menus++;
            await Ui.choose('Settings', <String>['Heap']);
            await Ui.step(() => Ui.input('Heap size'));
          }
        }),
        throwsA(isA<PromptBackNavigation>()),
      );
      expect(menus, 2);
    });

    test('the menu shows what the last step finished', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[Keys.enter]);
      await terminal.run(() async {
        Ui.report('Heap set to 6G');
        await Ui.choose('Settings', <String>['Heap']);
      });
      expect(terminal.dialogs.single, contains('Heap set to 6G'));
      expect(FlowNotice.take()?.message, 'Heap set to 6G');
    });
  });

  group('Ctrl-C goes back instead of ending the program', () {
    final Map<String, Future<Object?> Function()> prompts =
        <String, Future<Object?> Function()>{
          'menu': () => Ui.choose('Pick', <String>['one', 'two']),
          'checklist': () => Ui.checklist('Pick', <String>['one']),
          'input': () => Ui.input('Name'),
          'secret': () => Ui.secret('PIN'),
          'confirm': () => Ui.confirm('Continue?'),
          'pause': () async {
            Ui.error('Failed');
            await Ui.pause();
            return null;
          },
        };
    for (final MapEntry<String, Future<Object?> Function()> prompt
        in prompts.entries) {
      test(prompt.key, () async {
        final ScriptedTerminal terminal = ScriptedTerminal(<String>[
          Keys.ctrlC,
        ]);
        await expectLater(
          terminal.run(prompt.value),
          throwsA(isA<PromptBackNavigation>()),
        );
      });
    }
  });
}
