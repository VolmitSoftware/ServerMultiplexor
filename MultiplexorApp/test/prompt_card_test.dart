import 'package:multiplexor/utils/prompt/prompt_layer.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:multiplexor/utils/user_prompt.dart';
import 'package:test/test.dart';

import 'support/scripted_terminal.dart';

void main() {
  /// Where [text] is in the card [flow] opens.
  Future<(int, int)> cell(Future<Object?> Function() flow, String text) async {
    final ScriptedTerminal probe = ScriptedTerminal(<String>[Keys.escape]);
    await expectLater(probe.run(flow), throwsA(isA<PromptBackNavigation>()));
    return probe.find(text);
  }

  group('input', () {
    Future<String> name() => Ui.input('Instance name');

    test('is titled with its question', () async {
      final (int row, int _) = await cell(name, 'Instance name');
      final (int chips, int _) = await cell(name, 'Enter Accept');
      expect(chips - row, 5);
    });

    test('asks a question too long for the title above the field', () async {
      final String question = 'A long question ' * 8;
      final (int title, int _) = await cell(() => Ui.input(question), 'Input');
      final (int row, int _) = await cell(
        () => Ui.input(question),
        'A long question',
      );
      expect(row, greaterThan(title));
    });

    test('its chips accept and go back', () async {
      final (int row, int column) = await cell(name, 'Enter Accept');
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        'lobby',
        Keys.move(row, column),
        Keys.click(row, column),
      ]);
      expect(await terminal.run(name), 'lobby');
      final (int backRow, int backColumn) = await cell(name, 'Esc Back');
      await expectLater(
        ScriptedTerminal(<String>[
          'lobby',
          Keys.click(backRow, backColumn),
        ]).run(name),
        throwsA(isA<PromptBackNavigation>()),
      );
    });

    test('a click outside keeps what was typed', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        'lob',
        Keys.click(1, 1),
        'by',
        Keys.enter,
      ]);
      expect(await terminal.run(name), 'lobby');
    });
  });

  group('a flow for another machine', () {
    Future<String> card(Future<Object?> Function() flow) async {
      final ScriptedTerminal probe = ScriptedTerminal(<String>[Keys.escape]);
      await expectLater(
        probe.run(() => PromptLayer.at('Ohio box', flow)),
        throwsA(isA<PromptBackNavigation>()),
      );
      return probe.dialogs.last;
    }

    test('names it on every dialog', () async {
      for (final Future<Object?> Function() flow
          in <Future<Object?> Function()>[
            () => Ui.input('Network name'),
            () => Ui.input('A long question ' * 8),
            () => Ui.confirm('Create this network?'),
            () => Ui.choose('Pick', <String>['a', 'b']),
            () => Ui.checklist('Server types', <String>['Paper', 'Purpur']),
          ]) {
        expect(await card(flow), contains('Ohio box'));
      }
    });

    test('names it in the result unless that does already', () async {
      Future<String> report(String message) =>
          PromptLayer.at('Ohio box', () async {
            Ui.report(message);
            return FlowNotice.take()!.message;
          });
      expect(await report('Added EssentialsX'), 'Ohio box · Added EssentialsX');
      expect(await report('Created a on Ohio box'), 'Created a on Ohio box');
      Ui.report('Added EssentialsX');
      expect(FlowNotice.take()!.message, 'Added EssentialsX');
    });
  });

  group('confirm', () {
    Future<bool> ask({bool defaultValue = true, bool destructive = false}) =>
        Ui.confirm(
          'Delete lobby?',
          defaultValue: defaultValue,
          destructive: destructive,
        );

    Future<bool> answer(List<String> keys, {bool defaultValue = true}) =>
        ScriptedTerminal(keys).run(() => ask(defaultValue: defaultValue));

    test('Enter takes the default', () async {
      expect(await answer(<String>[Keys.enter]), isTrue);
      expect(await answer(<String>[Keys.enter], defaultValue: false), isFalse);
    });

    test('y and n answer directly', () async {
      expect(await answer(<String>['n']), isFalse);
      expect(await answer(<String>['Y'], defaultValue: false), isTrue);
    });

    test('arrows and Tab move between the buttons', () async {
      expect(await answer(<String>[Keys.right, Keys.enter]), isFalse);
      expect(await answer(<String>[Keys.right, Keys.left, Keys.enter]), isTrue);
      expect(await answer(<String>[Keys.tab, Keys.enter]), isFalse);
      expect(await answer(<String>[Keys.down, Keys.enter]), isFalse);
    });

    test('every row of a button answers a click', () async {
      final (int row, int column) = await cell(ask, 'No');
      for (final int offset in <int>[-1, 0, 1]) {
        expect(
          await answer(<String>[Keys.click(row + offset, column)]),
          isFalse,
        );
      }
    });

    test('the pointer marks the button it is over', () async {
      final (int row, int column) = await cell(ask, 'No');
      expect(
        await answer(<String>[Keys.move(row, column), Keys.enter]),
        isFalse,
      );
    });

    test('Back goes back', () async {
      final (int row, int column) = await cell(ask, 'Esc Back');
      await expectLater(
        answer(<String>[Keys.click(row, column)]),
        throwsA(isA<PromptBackNavigation>()),
      );
    });
  });

  group('pause', () {
    Future<Object?> failed() async {
      Ui.error('Build failed');
      await Ui.pause();
      return null;
    }

    test('any key continues, moving the pointer does not', () async {
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[
        Keys.move(3, 3),
        'x',
      ]);
      await terminal.run(failed);
      expect(terminal.finished, isTrue);
      expect(terminal.shows('Build failed'), isTrue);
    });

    test('its chips continue and go back', () async {
      final (int row, int column) = await cell(failed, 'Enter Continue');
      await ScriptedTerminal(<String>[Keys.click(row, column)]).run(failed);
      final (int backRow, int backColumn) = await cell(failed, 'Esc Back');
      await expectLater(
        ScriptedTerminal(<String>[Keys.click(backRow, backColumn)]).run(failed),
        throwsA(isA<PromptBackNavigation>()),
      );
    });
  });

  group('every size and theme', () {
    tearDown(() => Ui.themeOverride = null);

    final Map<String, Future<Object?> Function()> cards =
        <String, Future<Object?> Function()>{
          'input': () => Ui.input('界' * 40, initialValue: '生存服务器' * 20),
          'secret': () => Ui.secret('PIN'),
          'confirm': () => Ui.confirm('Delete 生存服务器 and its backups?'),
          'pause': () async {
            Ui.error('Build failed 界');
            await Ui.pause();
            return null;
          },
          'checklist': () => Ui.checklist('Types', <String>[
            for (int i = 0; i < 40; i++) '生存服务器 $i',
          ]),
          'menu': () => Ui.choose('Types', <String>[
            for (int i = 0; i < 40; i++) 'Type $i',
          ]),
        };
    for (final MapEntry<String, Future<Object?> Function()> card
        in cards.entries) {
      test(card.key, () async {
        for (final MonitorTheme theme in <MonitorTheme>[
          MonitorTheme.plain(),
          MonitorTheme.plainAscii(),
          MonitorTheme.detect(
            env: const <String, String>{
              'COLORTERM': 'truecolor',
              'LANG': 'en_US.UTF-8',
            },
            isTty: true,
          ),
        ]) {
          Ui.themeOverride = theme;
          for (final (int, int) size in <(int, int)>[
            (30, 12),
            (60, 20),
            (80, 24),
            (140, 44),
          ]) {
            final ScriptedTerminal terminal = ScriptedTerminal(
              <String>[Keys.ctrlC],
              columns: size.$1,
              lines: size.$2,
            );
            await expectLater(
              terminal.run(card.value),
              throwsA(isA<PromptBackNavigation>()),
              reason: '$size',
            );
            expect(terminal.dialogs, hasLength(1), reason: '$size');
            expect(terminal.shows('Resize'), isFalse, reason: '$size');
            // The narrowest cards keep the first chips only.
            expect(
              terminal.shows('Back'),
              size.$1 >= 60 ? isTrue : anything,
              reason: '$size',
            );
            for (final String row in terminal.dialogs.single.split('\n')) {
              expect(
                Ansi.visibleLength(row.trimRight()),
                lessThanOrEqualTo(size.$1),
              );
            }
          }
        }
      });
    }
  });
}
