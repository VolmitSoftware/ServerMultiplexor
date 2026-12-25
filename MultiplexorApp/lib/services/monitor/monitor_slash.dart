/// The `/` commands of the dashboard's prompt and the servers they name.
library;

import '../runtime_state.dart';
import 'monitor_frame_util.dart';

/// What the words after a command mean.
enum SlashArgument { none, servers, text, choice }

enum SlashCommand {
  start('Start', SlashArgument.servers),
  stop('Stop', SlashArgument.servers),
  restart('Restart', SlashArgument.servers),
  forcestop('Force stop', SlashArgument.servers),
  delete('Delete', SlashArgument.servers),
  backup('Back up', SlashArgument.servers),
  send('Send a console command', SlashArgument.text),
  attach('Open the full console', SlashArgument.servers),
  details('Charts', SlashArgument.servers),
  actions('Server actions', SlashArgument.servers),
  open('Open the server folder', SlashArgument.servers),
  select('Check servers', SlashArgument.servers),
  uncheck('Uncheck servers', SlashArgument.servers),
  filter('Filter the list', SlashArgument.text),
  sort('Sort the list', SlashArgument.choice),
  console('Console', SlashArgument.none),
  log('Log file', SlashArgument.none),
  warnings('Warnings and errors', SlashArgument.none),
  errors('Errors', SlashArgument.none),
  find('Find in the console', SlashArgument.text),
  copy('Copy the selected or visible lines', SlashArgument.none),
  wrap('Wrap long lines', SlashArgument.none),
  zoom('Full-size console', SlashArgument.none),
  range('Chart range', SlashArgument.choice),
  scene('Space scene', SlashArgument.choice),
  create('New server', SlashArgument.none),
  projects('Projects', SlashArgument.none),
  builds('Server builds', SlashArgument.none),
  networks('Networks', SlashArgument.none),
  consoles('All consoles', SlashArgument.none),
  versions('Server software versions', SlashArgument.none),
  local('Local servers', SlashArgument.none),
  remote('Remote servers', SlashArgument.none),
  activity('Activity', SlashArgument.none),
  workspace('Workspace', SlashArgument.none),
  keys('Keyboard shortcuts', SlashArgument.none),
  quit('Quit', SlashArgument.none);

  const SlashCommand(this.label, this.argument);

  final String label;
  final SlashArgument argument;

  static SlashCommand? named(String name) {
    final String wanted = name.toLowerCase();
    for (final SlashCommand command in values) {
      if (command.name == wanted) return command;
    }
    return _aliases[wanted];
  }

  /// Names Minecraft uses itself, such as `kill` and `help`, are left to the
  /// server.
  static const Map<String, SlashCommand> _aliases = <String, SlashCommand>{
    'new': create,
    'check': select,
    'search': find,
    'folder': open,
    'background': scene,
    'space': scene,
    'exit': quit,
  };
}

typedef SlashCall = ({SlashCommand? command, String name, String argument});

/// Reads `/name argument`. The command is null for a name nothing answers to.
SlashCall parseSlash(String text) {
  final String body = text.trimLeft().replaceFirst('/', '').trimLeft();
  final int space = body.indexOf(' ');
  final String name = space < 0 ? body : body.substring(0, space);
  return (
    command: SlashCommand.named(name),
    name: name,
    argument: space < 0 ? '' : body.substring(space + 1).trim(),
  );
}

/// Names for groups of servers, accepted wherever a server name is.
const List<String> slashServerGroups = <String>[
  'all',
  'running',
  'stopped',
  'checked',
];

/// The servers [argument] names, in list order. Words are group names,
/// platforms, server names or patterns with `*`; without any it is the
/// checked servers, else the focused one. Throws a [FormatException] for a
/// word that matches nothing.
List<String> slashTargets(
  String argument, {
  required MonitorSnapshot snapshot,
  required Set<String> checked,
  required String? focused,
}) {
  final List<String> words = argument
      .toLowerCase()
      .split(RegExp(r'[\s,]+'))
      .where((String word) => word.isNotEmpty)
      .toList();
  if (words.isEmpty) {
    final List<String> marked = snapshot.instances
        .where(checked.contains)
        .toList();
    return marked.isNotEmpty ? marked : <String>[?focused];
  }
  final Set<String> targets = <String>{};
  for (final String word in words) {
    final Iterable<String> found = _slashWord(word, snapshot, checked);
    if (found.isEmpty) {
      throw FormatException(switch (word) {
        'all' => 'No servers',
        'running' || 'stopped' || 'checked' => 'No $word servers',
        _ => 'No server matches $word',
      });
    }
    targets.addAll(found);
  }
  return snapshot.instances.where(targets.contains).toList();
}

/// What a command calls [id]: its name, after the machine when it is on an
/// added one. A plain name never reaches a server there by accident.
String slashName(MonitorSnapshot snapshot, String id) =>
    switch (snapshot.addedMachineFor(id)) {
      null => snapshot.nameFor(id),
      final MonitorMachine machine => '${machine.id}:${snapshot.nameFor(id)}',
    };

Iterable<String> _slashWord(
  String word,
  MonitorSnapshot snapshot,
  Set<String> checked,
) {
  RuntimeState? state(String id) => snapshot.latestFor(id)?.state;
  String name(String id) => slashName(snapshot, id).toLowerCase();
  final Iterable<String> exact = snapshot.instances.where(
    (String id) => name(id) == word || id.toLowerCase() == word,
  );
  if (exact.isNotEmpty) return exact;
  switch (word) {
    case 'all':
      return snapshot.instances;
    case 'running':
      return snapshot.instances.where(
        (String id) => state(id) != null && state(id) != RuntimeState.stopped,
      );
    case 'stopped':
      return snapshot.instances.where(
        (String id) => state(id) == RuntimeState.stopped,
      );
    case 'checked':
      return snapshot.instances.where(checked.contains);
  }
  if (snapshot.view == MonitorView.local) {
    final Iterable<String> platform = snapshot.instances.where(
      (String id) => snapshot.consumerFor(id).shortName == word,
    );
    if (platform.isNotEmpty) return platform;
  }
  final Iterable<String> machine = snapshot.instances.where((String id) {
    final MonitorMachine? machine = snapshot.machineFor(id);
    return machine?.id == word || machine?.name.toLowerCase() == word;
  });
  if (machine.isNotEmpty) return machine;
  if (!word.contains('*')) return const <String>[];
  final RegExp pattern = RegExp(
    '^${word.split('*').map(RegExp.escape).join('.*')}\$',
  );
  return snapshot.instances.where((String id) => pattern.hasMatch(name(id)));
}

/// One row of the list above the prompt. [text] replaces what was typed.
final class SlashSuggestion {
  const SlashSuggestion(this.label, this.detail, this.text);

  final String label;
  final String detail;
  final String text;
}

/// What could complete [text]: command names while the first word is typed,
/// then servers or the [choices] of the command.
List<SlashSuggestion> slashSuggestions(
  String text, {
  required MonitorSnapshot snapshot,
  required Set<String> checked,
  required bool Function(SlashCommand command) available,
  required List<String> Function(SlashCommand command) choices,
}) {
  final String body = text.trimLeft().replaceFirst('/', '');
  final int space = body.indexOf(' ');
  if (space < 0) {
    return <SlashSuggestion>[
      for (final SlashCommand command in _ranked(
        SlashCommand.values.where(available),
        body,
        (SlashCommand command) => <String>[command.name, command.label],
      ))
        SlashSuggestion(
          '/${command.name}',
          command.label.toLowerCase().replaceAll(' ', '') == command.name
              ? ''
              : command.label,
          '/${command.name}',
        ),
    ];
  }
  final SlashCommand? command = SlashCommand.named(body.substring(0, space));
  if (command == null || !available(command)) return const <SlashSuggestion>[];
  final int start = text.lastIndexOf(' ') + 1;
  final String before = text.substring(0, start);
  final String word = text.substring(start);
  switch (command.argument) {
    case SlashArgument.none || SlashArgument.text:
      return const <SlashSuggestion>[];
    case SlashArgument.choice:
      return <SlashSuggestion>[
        for (final String choice in _ranked(
          choices(command),
          body.substring(space + 1).trim(),
          (String choice) => <String>[choice],
        ))
          SlashSuggestion(choice, '', '/${command.name} $choice'),
      ];
    case SlashArgument.servers:
      final Set<String> used = before.toLowerCase().split(' ').toSet();
      final Map<String, String> words = <String, String>{
        for (final String group in slashServerGroups)
          if (_slashWord(group, snapshot, checked).length case final int count
              when count > 0)
            group: '$count',
        if (snapshot.view == MonitorView.local)
          for (final String platform
              in snapshot.instances
                  .map((String id) => snapshot.consumerFor(id).shortName)
                  .toSet())
            platform: '${_slashWord(platform, snapshot, checked).length}',
        for (final MonitorMachine machine in snapshot.machines.skip(1))
          machine.id: '${_slashWord(machine.id, snapshot, checked).length}',
        for (final String id in snapshot.instances)
          slashName(snapshot, id): snapshot.latestFor(id)?.state.name ?? '',
      };
      return <SlashSuggestion>[
        for (final String choice in _ranked(
          words.keys.where((String key) => !used.contains(key.toLowerCase())),
          word,
          (String choice) => <String>[choice],
        ))
          SlashSuggestion(choice, words[choice]!, '$before$choice'),
      ];
  }
}

/// [items] that match [typed], best first: a name that starts with it, then
/// a word inside that does, then one that contains it.
List<T> _ranked<T>(
  Iterable<T> items,
  String typed,
  List<String> Function(T item) names,
) {
  final String wanted = typed.toLowerCase();
  if (wanted.isEmpty) return items.toList();
  int? score(T item) {
    for (final (int index, String name) in names(item).indexed) {
      final String text = name.toLowerCase();
      if (index == 0 && text.startsWith(wanted)) return 0;
      if (RegExp('(?:^|[^a-z0-9])${RegExp.escape(wanted)}').hasMatch(text)) {
        return 1 + index;
      }
      if (index == 0 && text.contains(wanted)) return 3;
    }
    return null;
  }

  final List<(int, int, T)> scored =
      <(int, int, T)>[
        for (final (int index, T item) in items.indexed)
          if (score(item) case final int value) (value, index, item),
      ]..sort((left, right) {
        final int order = left.$1.compareTo(right.$1);
        return order != 0 ? order : left.$2.compareTo(right.$2);
      });
  return <T>[for (final (int, int, T) entry in scored) entry.$3];
}
