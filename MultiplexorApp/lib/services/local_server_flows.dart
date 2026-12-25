import '../models/backup_summary.dart';
import '../models/consumer_profile.dart';
import '../utils/input_rules.dart';
import '../utils/process_runner.dart';
import '../utils/user_prompt.dart';

import 'quiet_command.dart';
import 'runtime_settings_prompts.dart';
import 'server_commands.dart';

enum _BackupAction { create, prune, open }

enum _RuntimeAction {
  show,
  check,
  java,
  heap,
  preset,
  wrap,
  logFormat,
  reset,
  swarm,
  sessions,
}

/// The prompts behind the actions of one local server.
final class LocalServerFlows {
  const LocalServerFlows(this.commands, {this.runSwarm, this.playerSessions});

  final ServerCommands commands;
  final Future<void> Function(String name)? runSwarm;
  final Future<void> Function(String name)? playerSessions;

  Future<void> setPort(String name) async {
    final String? currentText = await Ui.shielded(
      () => commands.captureStdoutLine(<String>['instance', 'port', name]),
    );
    final int? current = int.tryParse(currentText ?? '');
    final int port = int.parse(
      await Ui.input(
        'Port for $name',
        initialValue:
            '${current ?? await commands.availableInstancePort(name)}',
        validator: (String value) {
          final int? number = int.tryParse(value);
          return number != null && number >= 1 && number <= 65535;
        },
        validationMessage: 'Use a port from 1 to 65535.',
      ),
    );
    if (port == current) return;
    final String identity = '${commands.effectiveConsumer.shortName}/$name';
    final List<String> owners =
        ((await commands.configuredInstancePorts())[port] ?? const <String>[])
            .where((String owner) => owner != identity)
            .toList(growable: false);
    if (owners.isNotEmpty &&
        !await Ui.confirm(
          'Port $port is also used by ${owners.join(', ')}. Use it anyway?',
        )) {
      return;
    }
    await commands.quiet(
      <String>['instance', 'port', name, '$port'],
      doing: 'Setting the port',
      done: 'Port for $name set to $port',
    );
  }

  Future<void> lock(String name) async {
    String pin;
    while (true) {
      pin = await Ui.secret(
        'New PIN for $name',
        validator: RegExp(r'^\d{4,12}$').hasMatch,
        validationMessage: 'Use 4 to 12 digits.',
      );
      if (await Ui.secret('Repeat the PIN') == pin) break;
      Ui.error('PINs do not match.');
    }
    await commands.quiet(
      <String>['instance', 'lock', name, '--pin', pin],
      doing: 'Locking $name',
      done: 'Locked $name',
    );
  }

  Future<void> unlock(String name) async {
    while (true) {
      final String pin = await Ui.secret('PIN for $name');
      final CapturedResult result = await Ui.shielded(
        () => commands.capture(<String>[
          'instance',
          'unlock',
          name,
          '--pin',
          pin,
        ]),
      );
      if (result.success) {
        Ui.report('Unlocked $name');
        return;
      }
      Ui.error(failureText(result));
    }
  }

  Future<void> isolate(String name) => commands.quiet(
    <String>['instance', 'isolated', name, 'true'],
    doing: 'Isolating $name',
    done: 'Isolated $name',
  );

  Future<void> share(String name) async {
    final bool plugins = commands.effectiveConsumer == ConsumerProfile.plugin;
    final CapturedResult result = await Ui.spin('Sharing $name', () async {
      final CapturedResult shared = await commands.capture(<String>[
        'instance',
        'isolated',
        name,
        'false',
      ]);
      return shared.success
          ? commands.capture(<String>[
              plugins ? 'plugins' : 'mods',
              'sync',
              '--all',
            ])
          : shared;
    });
    if (result.success) {
      Ui.report('$name receives shared drop-ins again');
    } else {
      await showFailure(result);
    }
  }

  /// Asks for the name of a new server, starting from the first free one of
  /// [suggestions], or the last when all are taken.
  Future<String> unusedName(String prompt, List<String> suggestions) async {
    final CapturedResult listed = await Ui.shielded(
      () => commands.capture(<String>['instance', 'list']),
    );
    if (!listed.success) throw StateError(listed.stderr.trim());
    final Set<String> taken = <String>{
      for (final String line in listed.stdout.split('\n'))
        line.replaceAll(' (active)', '').trim().toLowerCase(),
    };
    return Ui.input(
      prompt,
      initialValue: suggestions.firstWhere(
        (String name) => !taken.contains(name.toLowerCase()),
        orElse: () => suggestions.last,
      ),
      validator: (String value) =>
          isValidInstanceName(value) && !taken.contains(value.toLowerCase()),
      validationMessage:
          'Choose an unused name with letters, numbers, dots, dashes or underscores.',
    );
  }

  Future<void> clone(String name) async {
    final String target = await unusedName(
      'Name for the copy of $name',
      <String>['$name-copy'],
    );
    await commands.quiet(
      <String>['instance', 'clone', name, target],
      doing: 'Cloning $name',
      done: 'Cloned $name to $target',
    );
  }

  Future<void> backups(String name, {required bool running}) async {
    while (true) {
      final List<BackupSummary> stored = await Ui.shielded(
        () => commands.listBackups(name),
      );
      if (running && stored.isEmpty) {
        Ui.report('$name has no backups');
        return;
      }
      final (_BackupAction, BackupSummary?) choice =
          await menuSelect<(_BackupAction, BackupSummary?)>(
            'Backups for $name',
            <MenuEntry<(_BackupAction, BackupSummary?)>>[
              if (!running)
                const MenuEntry<(_BackupAction, BackupSummary?)>(
                  'Create backup',
                  value: (_BackupAction.create, null),
                  shortcut: 'c',
                ),
              if (stored.length > 1)
                MenuEntry<(_BackupAction, BackupSummary?)>(
                  'Prune old backups',
                  value: (_BackupAction.prune, null),
                  shortcut: 'p',
                  detail: '${stored.length} stored',
                ),
              for (final BackupSummary backup in stored)
                MenuEntry<(_BackupAction, BackupSummary?)>(
                  backup.id,
                  value: (_BackupAction.open, backup),
                  detail: backup.label.isEmpty
                      ? backup.createdAt.toLocal().toString()
                      : backup.label,
                ),
            ],
            initialIndex: running && stored.length > 1 ? 1 : 0,
            footer: running ? 'Stop $name to create a backup' : null,
          );
      await Ui.step<void>(
        () => switch (choice) {
          (_BackupAction.create, _) => _createBackup(name),
          (_BackupAction.prune, _) => _pruneBackups(name, stored.length),
          (_BackupAction.open, final BackupSummary? backup) => _openBackup(
            name,
            backup!.id,
            running: running,
          ),
        },
      );
    }
  }

  Future<void> _createBackup(String name) async {
    final String label = await Ui.input('Backup label (optional)');
    await commands.quiet(
      <String>[
        'backup',
        'create',
        name,
        if (label.isNotEmpty) ...<String>['--label', label],
      ],
      doing: 'Backing up $name',
      done: 'Backed up $name',
    );
  }

  Future<void> _pruneBackups(String name, int stored) async {
    final int keep = int.parse(
      await Ui.input(
        'Newest backups to keep',
        initialValue: '${stored > 10 ? 10 : stored - 1}',
        validator: (String value) {
          final int? number = int.tryParse(value);
          return number != null && number >= 0 && number < stored;
        },
        validationMessage: 'Use a number from 0 to ${stored - 1}.',
      ),
    );
    final int removed = stored - keep;
    if (!await Ui.confirm(
      removed == 1
          ? 'Delete the oldest backup of $name?'
          : 'Delete the $removed oldest backups of $name?',
      destructive: true,
    )) {
      return;
    }
    await commands.quiet(
      <String>['backup', 'prune', name, '--keep', '$keep'],
      doing: 'Deleting old backups',
      done: 'Deleted $removed backup${removed == 1 ? '' : 's'} of $name',
    );
  }

  Future<void> _openBackup(
    String name,
    String id, {
    required bool running,
  }) async {
    final String action = await menuSelect<String>(id, <MenuEntry<String>>[
      const MenuEntry<String>('Verify', value: 'verify', shortcut: 'v'),
      const MenuEntry<String>('Restore', value: 'restore', shortcut: 'r'),
      MenuEntry<String>(
        'Delete',
        value: 'delete',
        shortcut: 'd',
        labelColor: Ui.theme.crit,
      ),
    ]);
    final String? question = switch (action) {
      'restore' =>
        'Restore $name from $id? '
            '${running ? 'The server stops, and its' : 'Its'} '
            'worlds and settings are replaced.',
      'delete' => 'Delete backup $id?',
      _ => null,
    };
    if (question != null && !await Ui.confirm(question, destructive: true)) {
      return;
    }
    final (String doing, String done) = switch (action) {
      'restore' => ('Restoring $name', 'Restored $name from $id'),
      'delete' => ('Deleting $id', 'Deleted backup $id'),
      _ => ('Verifying $id', 'Backup $id is intact'),
    };
    await commands.quiet(
      <String>['backup', action, name, id],
      doing: doing,
      done: done,
    );
  }

  Future<void> runtime(String name, {required bool isolated}) async {
    final RuntimeSettingsPrompts prompts = RuntimeSettingsPrompts(
      commands,
      instance: name,
    );
    _RuntimeAction last = _RuntimeAction.heap;
    while (true) {
      final RuntimeSettings current = await Ui.shielded(prompts.load);
      final List<MenuEntry<_RuntimeAction>> entries =
          <MenuEntry<_RuntimeAction>>[
            MenuEntry<_RuntimeAction>(
              'Heap size',
              value: _RuntimeAction.heap,
              shortcut: 'h',
              detail: current.heap,
            ),
            MenuEntry<_RuntimeAction>(
              'Flag profile',
              value: _RuntimeAction.preset,
              shortcut: 'f',
              detail: current.preset,
            ),
            MenuEntry<_RuntimeAction>(
              'Java executable',
              value: _RuntimeAction.java,
              shortcut: 'j',
              detail: current.java,
            ),
            MenuEntry<_RuntimeAction>(
              'Console line wrap',
              value: _RuntimeAction.wrap,
              shortcut: 'w',
              detail: current.wrap ? 'on' : 'off',
            ),
            MenuEntry<_RuntimeAction>(
              'Console log format',
              value: _RuntimeAction.logFormat,
              shortcut: 'l',
              detail: current.logFormat,
            ),
            const MenuEntry<_RuntimeAction>(
              'Use consumer defaults',
              value: _RuntimeAction.reset,
            ),
            const MenuEntry<_RuntimeAction>.separator(),
            const MenuEntry<_RuntimeAction>(
              'Show effective settings',
              value: _RuntimeAction.show,
            ),
            const MenuEntry<_RuntimeAction>(
              'Check Java compatibility',
              value: _RuntimeAction.check,
            ),
            if (isolated && runSwarm != null)
              const MenuEntry<_RuntimeAction>(
                'Run bot swarm',
                value: _RuntimeAction.swarm,
              ),
            if (isolated && playerSessions != null)
              const MenuEntry<_RuntimeAction>(
                'Persistent player sessions',
                value: _RuntimeAction.sessions,
              ),
          ];
      last = await menuSelect<_RuntimeAction>(
        'Runtime for $name',
        entries,
        initialIndex: entries.indexWhere(
          (MenuEntry<_RuntimeAction> entry) => entry.value == last,
        ),
      );
      await Ui.step<void>(
        () => switch (last) {
          _RuntimeAction.show || _RuntimeAction.check => commands.show(<String>[
            'runtime',
            'settings',
            last.name,
            '--instance',
            name,
          ], doing: 'Reading runtime settings'),
          _RuntimeAction.java => prompts.java(current),
          _RuntimeAction.heap => prompts.heap(current),
          _RuntimeAction.preset => prompts.preset(current),
          _RuntimeAction.wrap => prompts.wrap(current),
          _RuntimeAction.logFormat => prompts.logFormat(current),
          _RuntimeAction.reset => _useDefaults(name, prompts),
          _RuntimeAction.swarm => runSwarm!(name),
          _RuntimeAction.sessions => playerSessions!(name),
        },
      );
    }
  }

  Future<void> _useDefaults(String name, RuntimeSettingsPrompts prompts) async {
    if (await Ui.confirm(
      'Remove the runtime settings of $name?',
      destructive: true,
    )) {
      await prompts.reset();
    }
  }
}
