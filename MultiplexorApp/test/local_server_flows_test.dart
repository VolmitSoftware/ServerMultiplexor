import 'package:multiplexor/models/backup_summary.dart';
import 'package:multiplexor/services/local_server_flows.dart';
import 'package:multiplexor/utils/user_prompt.dart';
import 'package:test/test.dart';

import 'support/fake_commands.dart';
import 'support/scripted_terminal.dart';

void main() {
  late FakeCommands commands;
  late LocalServerFlows flows;

  setUp(() {
    commands = FakeCommands();
    flows = LocalServerFlows(commands);
  });
  tearDown(FlowNotice.take);

  /// Runs [flow] with [keys] and lets the last Escape leave its menu.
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

  group('set port', () {
    setUp(() {
      commands
        ..answer('instance port lobby', '25565\n')
        ..ports = <int, List<String>>{
          25565: <String>['plugin/lobby'],
          25570: <String>['plugin/hub', 'forge/mods'],
        };
    });

    test('the current port is edited in one field', () async {
      await run(() => flows.setPort('lobby'), <String>[
        Keys.backspace,
        '9',
        Keys.enter,
      ]);
      expect(commands.calls.last, 'instance port lobby 25569');
      expect(FlowNotice.take()?.message, 'Port for lobby set to 25569');
    });

    test('an unchanged port runs nothing', () async {
      await run(() => flows.setPort('lobby'), <String>[Keys.enter]);
      expect(commands.calls, <String>['instance port lobby']);
    });

    test('a port another server uses is confirmed once', () async {
      final ScriptedTerminal terminal = await run(
        () => flows.setPort('lobby'),
        <String>[Keys.backspace, Keys.backspace, '70', Keys.enter, Keys.enter],
      );
      expect(terminal.shows('plugin/hub, forge/mods'), isTrue);
      expect(commands.calls.last, 'instance port lobby 25570');
    });

    test('an invalid port stays in the field', () async {
      final ScriptedTerminal terminal = await run(
        () => flows.setPort('lobby'),
        <String>['0', Keys.enter, Keys.backspace, Keys.backspace, Keys.enter],
      );
      expect(terminal.text, contains('Use a port from 1 to 65535.'));
      expect(commands.calls.last, 'instance port lobby 2556');
    });
  });

  group('lock', () {
    test('PINs that differ are asked for again', () async {
      final ScriptedTerminal terminal =
          await run(() => flows.lock('lobby'), <String>[
            '1234',
            Keys.enter,
            '1235',
            Keys.enter,
            '1234',
            Keys.enter,
            '1234',
            Keys.enter,
          ]);
      expect(terminal.shows('PINs do not match.'), isTrue);
      expect(commands.calls, <String>['instance lock lobby --pin 1234']);
      expect(FlowNotice.take()?.message, 'Locked lobby');
    });

    test('a short PIN is corrected in the field', () async {
      final ScriptedTerminal terminal = await run(
        () => flows.lock('lobby'),
        <String>['12', Keys.enter, '34', Keys.enter, '1234', Keys.enter],
      );
      expect(terminal.text, contains('Use 4 to 12 digits.'));
      expect(commands.calls, <String>['instance lock lobby --pin 1234']);
    });

    test('a wrong PIN is asked for again on unlock', () async {
      commands.fail(
        'instance unlock lobby --pin 1111',
        '[ERROR] Incorrect PIN\n',
      );
      final ScriptedTerminal terminal = await run(
        () => flows.unlock('lobby'),
        <String>['1111', Keys.enter, '1234', Keys.enter],
      );
      expect(terminal.shows('Incorrect PIN'), isTrue);
      expect(commands.calls.last, 'instance unlock lobby --pin 1234');
      expect(FlowNotice.take()?.message, 'Unlocked lobby');
    });
  });

  test('isolating and sharing need no confirmation', () async {
    await run(() => flows.isolate('lobby'), const <String>[]);
    await run(() => flows.share('lobby'), const <String>[]);
    expect(commands.calls, <String>[
      'instance isolated lobby true',
      'instance isolated lobby false',
      'plugins sync --all',
    ]);
  });

  group('clone', () {
    test('one field with a suggested name', () async {
      commands
        ..answer('instance list', 'lobby (active)\nhub\n')
        ..answer(
          'instance clone lobby lobby-copy',
          '[OK] Cloned instance: lobby -> lobby-copy (port 25571)\n',
        );
      await run(() => flows.clone('lobby'), <String>[Keys.enter]);
      expect(commands.calls.last, 'instance clone lobby lobby-copy');
      expect(FlowNotice.take()?.message, 'Cloned lobby to lobby-copy');
    });

    test('a taken name stays in the field', () async {
      commands.answer('instance list', 'lobby\nlobby-copy\n');
      final ScriptedTerminal terminal = await run(
        () => flows.clone('lobby'),
        <String>[Keys.enter, '2', Keys.enter],
      );
      expect(terminal.text, contains('Choose an unused name'));
      expect(commands.calls.last, 'instance clone lobby lobby-copy2');
    });
  });

  group('backups', () {
    BackupSummary backup(String id) =>
        BackupSummary(id: id, label: '', createdAt: DateTime.utc(2026, 12, 1));

    test('a new backup is reported in the menu without a pause', () async {
      final ScriptedTerminal terminal = await run(
        () => flows.backups('lobby', running: false),
        <String>[Keys.enter, 'before event', Keys.enter, Keys.escape],
      );
      expect(commands.calls, <String>[
        'backup create lobby --label before event',
      ]);
      expect(terminal.dialogs.last, contains('Backed up lobby'));
    });

    test('backing out of the label returns to the backups', () async {
      final ScriptedTerminal terminal = await run(
        () => flows.backups('lobby', running: false),
        <String>[Keys.enter, Keys.escape, Keys.escape],
      );
      expect(commands.calls, isEmpty);
      expect(terminal.dialogs.last, contains('Backups for lobby'));
    });

    test('a running server offers its backups but no new one', () async {
      commands.backups['lobby'] = <BackupSummary>[backup('b2'), backup('b1')];
      final ScriptedTerminal terminal = await run(
        () => flows.backups('lobby', running: true),
        <String>[Keys.escape],
      );
      expect(terminal.shows('Create backup'), isFalse);
      expect(terminal.shows('b2'), isTrue);
    });

    test('a running server without backups says so', () async {
      await run(() => flows.backups('lobby', running: true), const <String>[]);
      expect(FlowNotice.take()?.message, 'lobby has no backups');
    });

    test('a backup is deleted after one confirmation', () async {
      commands.backups['lobby'] = <BackupSummary>[backup('b2'), backup('b1')];
      await run(() => flows.backups('lobby', running: true), <String>[
        Keys.enter,
        'd',
        Keys.enter,
        Keys.escape,
      ]);
      expect(commands.calls, <String>['backup delete lobby b2']);
    });

    test('Escape in one backup returns to the list', () async {
      commands.backups['lobby'] = <BackupSummary>[backup('b1')];
      final ScriptedTerminal terminal = await run(
        () => flows.backups('lobby', running: true),
        <String>[Keys.enter, Keys.escape, Keys.escape],
      );
      expect(terminal.dialogs, hasLength(3));
      expect(commands.calls, isEmpty);
    });

    test('pruning keeps the newest backups', () async {
      commands.backups['lobby'] = <BackupSummary>[
        for (int i = 12; i > 0; i--) backup('b$i'),
      ];
      final ScriptedTerminal terminal = await run(
        () => flows.backups('lobby', running: true),
        <String>['p', Keys.enter, Keys.enter, Keys.escape],
      );
      expect(terminal.shows('Delete the 2 oldest backups of lobby?'), isTrue);
      expect(commands.calls, <String>['backup prune lobby --keep 10']);
    });
  });

  group('runtime', () {
    const String shown =
        'scope:          lobby\n'
        'java executable: java\n'
        'heap size:      4G\n'
        'flags profile:  aikar\n'
        'jvm args:       -XX:+UseG1GC\n'
        'console wrap:   off (long lines clip)\n'
        'console log:    minimal\n';

    setUp(
      () => commands.answer('runtime settings show --instance lobby', shown),
    );

    Iterable<String> changes() =>
        commands.calls.where((String call) => !call.contains(' show '));

    test('every setting shows its value', () async {
      final ScriptedTerminal terminal = await run(
        () => flows.runtime('lobby', isolated: false),
        <String>[Keys.escape],
      );
      for (final String text in <String>[
        'Java executable',
        '4G',
        'aikar',
        'Console line wrap',
        'Console log format',
        'minimal',
      ]) {
        expect(terminal.shows(text), isTrue, reason: text);
      }
    });

    test('wrap and log format are set for this server', () async {
      await run(() => flows.runtime('lobby', isolated: false), <String>[
        'w',
        Keys.down,
        Keys.enter,
        'l',
        Keys.down,
        Keys.enter,
        Keys.escape,
      ]);
      expect(changes(), <String>[
        'runtime settings set-wrap on --instance lobby',
        'runtime settings set-log-format default --instance lobby',
      ]);
    });

    test('another heap size is typed over the current one', () async {
      await run(() => flows.runtime('lobby', isolated: false), <String>[
        'h',
        'o',
        Keys.backspace,
        Keys.backspace,
        '512',
        Keys.enter,
        'm',
        Keys.enter,
        Keys.escape,
      ]);
      expect(changes(), <String>[
        'runtime settings set-heap 512M --instance lobby',
      ]);
    });

    test('Escape in a setting returns to the runtime menu', () async {
      final ScriptedTerminal terminal = await run(
        () => flows.runtime('lobby', isolated: false),
        <String>['j', Keys.escape, Keys.escape],
      );
      expect(changes(), isEmpty);
      expect(terminal.dialogs.last, contains('Runtime for lobby'));
    });
  });
}
