import 'package:multiplexor/services/quiet_command.dart';
import 'package:multiplexor/utils/user_prompt.dart';
import 'package:test/test.dart';

import 'support/fake_commands.dart';
import 'support/scripted_terminal.dart';

void main() {
  tearDown(FlowNotice.take);

  test('a command that works reports its result without a pause', () async {
    final FakeCommands commands = FakeCommands();
    final ScriptedTerminal terminal = ScriptedTerminal(const <String>[]);
    final bool worked = await terminal.run(
      () => commands.quiet(
        <String>['instance', 'port', 'lobby', '25570'],
        doing: 'Setting port',
        done: 'lobby uses port 25570',
      ),
    );
    expect(worked, isTrue);
    expect(commands.calls, <String>['instance port lobby 25570']);
    expect(FlowNotice.take()?.message, 'lobby uses port 25570');
  });

  test('a failure shows its error and waits for a key', () async {
    final FakeCommands commands = FakeCommands()
      ..fail('instance port lobby 25570', '[ERROR] Port 25570 is taken\n');
    final ScriptedTerminal terminal = ScriptedTerminal(<String>[Keys.enter]);
    final bool worked = await terminal.run(
      () => commands.quiet(
        <String>['instance', 'port', 'lobby', '25570'],
        doing: 'Setting port',
        done: 'lobby uses port 25570',
      ),
    );
    expect(worked, isFalse);
    expect(terminal.finished, isTrue);
    expect(terminal.shows('Port 25570 is taken'), isTrue);
    expect(terminal.text, isNot(contains('[ERROR]')));
    expect(FlowNotice.take(), isNull);
  });

  test(
    'a failure without error output shows what the command printed',
    () async {
      final FakeCommands commands = FakeCommands()
        ..answer('doctor', '[FAIL] Java missing\n', exitCode: 1);
      final ScriptedTerminal terminal = ScriptedTerminal(<String>[Keys.enter]);
      await terminal.run(
        () =>
            commands.quiet(<String>['doctor'], doing: 'Checking', done: 'Fine'),
      );
      expect(terminal.shows('Java missing'), isTrue);
    },
  );
}
