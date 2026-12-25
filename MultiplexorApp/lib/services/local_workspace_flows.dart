import 'dart:convert';

import '../models/build_version_catalog.dart';
import '../models/consumer_profile.dart';
import '../utils/input_rules.dart';
import '../utils/process_runner.dart';
import '../utils/user_prompt.dart';
import 'quiet_command.dart';
import 'server_commands.dart';

typedef _Check = ({bool passed, bool fixable, String text});
typedef _Content = ({String id, String title, String detail});

/// The prompts behind the actions of the whole local workspace.
final class LocalWorkspaceFlows {
  const LocalWorkspaceFlows(this.commands);

  final ServerCommands commands;

  Future<void> diagnostics() async {
    List<_Check>? checks = await _doctor(fix: false);
    if (checks != null && checks.any((_Check check) => check.fixable)) {
      _listProblems(checks);
      if (!await Ui.confirm('Fix these problems?')) return;
      checks = await _doctor(fix: true);
    }
    if (checks == null) return;
    if (checks.every((_Check check) => check.passed)) {
      Ui.report('Diagnostics: ${checks.length} checks passed');
      return;
    }
    _listProblems(checks);
    await Ui.pause();
  }

  void _listProblems(List<_Check> checks) {
    for (final _Check check in checks) {
      if (!check.passed) Ui.warn(check.text);
    }
  }

  /// Null when the checks could not run; the failure was shown.
  Future<List<_Check>?> _doctor({required bool fix}) async {
    final CapturedResult result = await Ui.spin(
      fix ? 'Fixing problems' : 'Running diagnostics',
      () => commands.capture(<String>['doctor', if (fix) '--fix', '--json']),
    );
    // Failed checks exit nonzero too, but still print their report.
    if (!result.stdout.trimLeft().startsWith('{')) {
      await showFailure(result);
      return null;
    }
    final Map<String, Object?> report =
        jsonDecode(result.stdout) as Map<String, Object?>;
    return <_Check>[
      for (final Map<String, Object?> check
          in (report['checks']! as List<Object?>).cast<Map<String, Object?>>())
        (
          passed: check['level'] == 'PASS',
          fixable: check['level'] != 'PASS' && check['fixable'] == true,
          text: '${check['name']}: ${check['detail']}',
        ),
    ];
  }

  /// Plugins or mods from Modrinth in the shared drop-ins.
  Future<void> content() async {
    final bool plugins = commands.effectiveConsumer == ConsumerProfile.plugin;
    while (true) {
      final List<_Content> installed = await _contentRows(
        <String>['content', 'list'],
        doing: 'Reading installed content',
        parse: (List<String> parts) =>
            (id: parts.first, title: parts.first, detail: parts[2]),
      );
      final String choice = await menuSelect<String>(
        plugins ? 'Shared plugins' : 'Shared mods',
        <MenuEntry<String>>[
          const MenuEntry<String>(
            'Search Modrinth',
            value: '/search',
            shortcut: 's',
          ),
          if (installed.isNotEmpty) ...<MenuEntry<String>>[
            const MenuEntry<String>(
              'Update all',
              value: '/update',
              shortcut: 'u',
            ),
            const MenuEntry<String>.separator('installed'),
            for (final _Content item in installed)
              MenuEntry<String>(
                item.title,
                value: item.id,
                detail: item.detail,
              ),
          ],
        ],
      );
      await Ui.step<void>(
        () => switch (choice) {
          '/search' => _searchContent(),
          '/update' => commands.quiet(
            <String>['content', 'update', '--all'],
            doing: 'Updating installed content',
            done: 'Updated all installed content',
          ),
          _ => _openContent(choice),
        },
      );
    }
  }

  Future<void> _openContent(String name) async {
    final String action = await menuSelect<String>(name, <MenuEntry<String>>[
      const MenuEntry<String>('Update', value: 'update', shortcut: 'u'),
      MenuEntry<String>(
        'Remove',
        value: 'remove',
        shortcut: 'r',
        labelColor: Ui.theme.crit,
      ),
    ]);
    if (action == 'remove' &&
        !await Ui.confirm(
          'Remove $name from the shared drop-ins?',
          destructive: true,
        )) {
      return;
    }
    await commands.quiet(
      <String>['content', action, name],
      doing: action == 'remove' ? 'Removing $name' : 'Updating $name',
      done: action == 'remove' ? 'Removed $name' : 'Updated $name',
    );
  }

  Future<String> _activeMinecraft() async {
    final String? active = await commands.captureStdoutLine(<String>[
      'instance',
      'current',
    ]);
    if (active == null) return '';
    final InstalledServerSoftware? software = await commands
        .installedServerSoftware(commands.effectiveConsumer, active);
    return software?.version.split(' ').first ?? '';
  }

  Future<void> _searchContent() async {
    String query = '';
    while (true) {
      query = await Ui.input(
        'Search Modrinth',
        initialValue: query,
        validator: (String value) => value.isNotEmpty,
        validationMessage: 'Enter a name.',
      );
      final List<_Content> results = await _contentRows(
        <String>['content', 'search', query],
        doing: 'Searching Modrinth',
        parse: (List<String> parts) => (
          id: parts.first,
          title: parts[1],
          detail: parts[2].replaceFirst('downloads=', 'downloads '),
        ),
      );
      if (results.isEmpty) {
        Ui.warn('No results for $query');
        continue;
      }
      final bool? installed = await Ui.step<bool>(() async {
        final _Content picked = await menuSelect<_Content>(
          'Results for $query',
          <MenuEntry<_Content>>[
            for (final _Content item in results)
              MenuEntry<_Content>(item.title, value: item, detail: item.detail),
          ],
        );
        final String version = await Ui.input(
          'Minecraft version',
          initialValue: await Ui.shielded(_activeMinecraft),
          validator: looksLikeMinecraftVersion,
          validationMessage: 'Use a version like 1.21.11 or 26.1.2.',
        );
        return commands.quiet(
          <String>['content', 'install', picked.id, '--mc', version],
          doing: 'Installing ${picked.title}',
          done: 'Installed ${picked.title}',
        );
      });
      if (installed == true) return;
    }
  }

  /// The two-space separated rows `content` commands print.
  Future<List<_Content>> _contentRows(
    List<String> args, {
    required String doing,
    required _Content Function(List<String> parts) parse,
  }) async {
    final CapturedResult result = await Ui.spin(
      doing,
      () => commands.capture(args),
    );
    if (!result.success) {
      await showFailure(result);
      throw const PromptBackNavigation();
    }
    return <_Content>[
      for (final String line in result.stdout.trim().split('\n'))
        if (line.split('  ') case final List<String> parts
            when parts.length > 2)
          parse(parts),
    ];
  }
}
