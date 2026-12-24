import 'dart:convert';

import 'package:multiplexor/services/local_workspace_flows.dart';
import 'package:multiplexor/utils/user_prompt.dart';
import 'package:test/test.dart';

import 'support/fake_commands.dart';
import 'support/scripted_terminal.dart';

void main() {
  late FakeCommands commands;
  late LocalWorkspaceFlows flows;

  setUp(() {
    commands = FakeCommands();
    flows = LocalWorkspaceFlows(commands);
  });
  tearDown(FlowNotice.take);

  Future<ScriptedTerminal> run(
    Future<void> Function() flow,
    List<String> keys,
  ) async {
    final ScriptedTerminal terminal = ScriptedTerminal(keys);
    await terminal.run(() async {
      try {
        await flow();
      } on PromptBackNavigation {
        // The dashboard is open again.
      }
    });
    expect(terminal.finished, isTrue, reason: 'unread keys');
    return terminal;
  }

  group('diagnostics', () {
    String report(List<(String, String, bool)> checks) =>
        jsonEncode(<String, Object>{
          'checks': <Map<String, Object>>[
            for (final (String level, String name, bool fixable) in checks)
              <String, Object>{
                'level': level,
                'name': name,
                'detail': 'detail of $name',
                'fixable': fixable,
              },
          ],
        });

    test('a healthy workspace needs no key press', () async {
      commands.answer(
        'doctor --json',
        report(<(String, String, bool)>[
          ('PASS', 'java', false),
          ('PASS', 'git', false),
        ]),
      );
      await run(flows.diagnostics, const <String>[]);
      expect(FlowNotice.take()?.message, 'Diagnostics: 2 checks passed');
    });

    test('problems that can be fixed offer the fix', () async {
      commands
        ..answer(
          'doctor --json',
          report(<(String, String, bool)>[
            ('PASS', 'java', false),
            ('WARN', 'forge instances', true),
          ]),
          exitCode: 1,
        )
        ..answer(
          'doctor --fix --json',
          report(<(String, String, bool)>[
            ('PASS', 'java', false),
            ('PASS', 'forge instances', true),
          ]),
        );
      final ScriptedTerminal terminal = await run(flows.diagnostics, <String>[
        Keys.enter,
      ]);
      expect(terminal.shows('forge instances: detail of'), isTrue);
      expect(terminal.shows('java: detail'), isFalse);
      expect(commands.calls, <String>['doctor --json', 'doctor --fix --json']);
      expect(FlowNotice.take()?.message, 'Diagnostics: 2 checks passed');
    });

    test('problems that need the user are listed without a fix', () async {
      commands.answer(
        'doctor --json',
        report(<(String, String, bool)>[('FAIL', 'java', false)]),
        exitCode: 1,
      );
      final ScriptedTerminal terminal = await run(flows.diagnostics, <String>[
        Keys.enter,
      ]);
      expect(terminal.shows('java: detail of java'), isTrue);
      expect(commands.calls, <String>['doctor --json']);
    });

    test('a doctor that cannot run shows its error', () async {
      commands.fail('doctor --json', '[ERROR] Workspace is locked\n');
      final ScriptedTerminal terminal = await run(flows.diagnostics, <String>[
        Keys.enter,
      ]);
      expect(terminal.shows('Workspace is locked'), isTrue);
    });
  });

  group('content', () {
    test('a search result installs for the chosen version', () async {
      commands
        ..answer('content list', '(none)\n')
        ..answer('instance current', 'lobby\n')
        ..software['lobby'] = (
          type: 'paper',
          name: 'lobby',
          version: '26.3 #41',
        )
        ..answer(
          'content search via version',
          'viaversion  ViaVersion  downloads=900  versions=1.21,1.20\n'
              'viabackwards  ViaBackwards  downloads=100\n',
        );
      await run(flows.content, <String>[
        's',
        'via version',
        Keys.enter,
        Keys.down,
        Keys.enter,
        Keys.enter,
        Keys.escape,
      ]);
      expect(
        commands.calls,
        contains('content install viabackwards --mc 26.3'),
      );
    });

    test('a search without results asks again', () async {
      commands
        ..answer('content list', '(none)\n')
        ..answer('content search zzz', '(none)\n');
      final ScriptedTerminal terminal = await run(flows.content, <String>[
        's',
        'zzz',
        Keys.enter,
        Keys.escape,
        Keys.escape,
      ]);
      expect(terminal.shows('No results for zzz'), isTrue);
    });

    test('installed content updates together or alone', () async {
      commands.answer(
        'content list',
        'viaversion  modrinth  5.0  ViaVersion.jar\n'
            'spark  modrinth  1.10  spark.jar\n',
      );
      await run(flows.content, <String>[
        'u',
        Keys.home,
        Keys.down,
        Keys.down,
        Keys.enter,
        'u',
        Keys.escape,
      ]);
      expect(
        commands.calls.where((String call) => call.contains(' update ')),
        <String>['content update --all', 'content update viaversion'],
      );
    });

    test('removing content is confirmed once', () async {
      commands.answer('content list', 'spark  modrinth  1.10  spark.jar\n');
      final ScriptedTerminal terminal = await run(flows.content, <String>[
        Keys.down,
        Keys.down,
        Keys.enter,
        'r',
        Keys.enter,
        Keys.escape,
      ]);
      expect(terminal.shows('Remove spark'), isTrue);
      expect(commands.calls, contains('content remove spark'));
    });
  });
}
