import 'package:multiplexor/services/monitor/monitor_list_view.dart';
import 'package:multiplexor/services/monitor/monitor_slash.dart';
import 'package:test/test.dart';

import 'support/monitor_fleet.dart';

void main() {
  test('a suggestion explains only what its name does not say', () {
    String detail(String name) => slashSuggestions(
      '/$name',
      snapshot: fleet(),
      checked: const <String>{},
      available: (_) => true,
      choices: (_) => const <String>[],
    ).first.detail;
    expect(detail('start'), '');
    expect(detail('forcestop'), '');
    expect(detail('attach'), 'Open the full console');
  });

  List<String> targets(String text, {Set<String> checked = const {}}) =>
      slashTargets(text, snapshot: fleet(), checked: checked, focused: 'lobby');

  test('reads the command, its aliases and the rest', () {
    expect(parseSlash('/stop all'), (
      command: SlashCommand.stop,
      name: 'stop',
      argument: 'all',
    ));
    expect(parseSlash('/NEW').command, SlashCommand.create);
    expect(parseSlash('/say hello there'), (
      command: null,
      name: 'say',
      argument: 'hello there',
    ));
  });

  test('servers are named by group, platform, name or pattern', () {
    expect(targets(''), <String>['lobby']);
    expect(targets('', checked: <String>{'modded', 'survival'}), <String>[
      'survival',
      'modded',
    ]);
    expect(targets('all'), hasLength(5));
    expect(targets('running'), <String>['lobby', 'survival', 'creative']);
    expect(targets('stopped'), <String>['skyblock', 'modded']);
    expect(targets('fabric'), <String>['modded']);
    expect(targets('s*, LOBBY'), <String>['lobby', 'survival', 'skyblock']);
    expect(() => targets('nope'), throwsFormatException);
    expect(() => targets('lobby nope'), throwsFormatException);
    expect(() => targets('checked'), throwsFormatException);
  });

  List<String> suggest(String text) => slashSuggestions(
    text,
    snapshot: fleet(),
    checked: const <String>{},
    available: (SlashCommand command) => command != SlashCommand.backup,
    choices: (SlashCommand command) => <String>['15m', '1h'],
  ).map((SlashSuggestion row) => row.label).toList();

  test('suggests commands by name first, then by what they say', () {
    expect(suggest('/'), hasLength(SlashCommand.values.length - 1));
    expect(suggest('/st'), <String>[
      '/start',
      '/stop',
      '/restart',
      '/forcestop',
    ]);
    expect(suggest('/folder'), contains('/open'));
    expect(suggest('/backup'), isEmpty);
  });

  test('suggests groups, platforms and servers not named yet', () {
    expect(suggest('/stop '), <String>[
      'all',
      'running',
      'stopped',
      'plugin',
      'fabric',
      'lobby',
      'survival',
      'creative',
      'skyblock',
      'modded',
    ]);
    expect(suggest('/stop lobby s'), <String>[
      'stopped',
      'survival',
      'skyblock',
    ]);
    expect(suggest('/range 1'), <String>['15m', '1h']);
    expect(suggest('/find x'), isEmpty);
  });

  group('list', () {
    test('filters on words from any column and keeps checked servers', () {
      final MonitorListView view = MonitorListView()..filter = 'fabric stop';
      expect(view.apply(fleet(), const <String>{}), <String>['modded']);
      expect(view.apply(fleet(), <String>{'lobby'}), <String>[
        'lobby',
        'modded',
      ]);
      view.filter = '25566';
      expect(view.apply(fleet(), const <String>{}), <String>['survival']);
    });

    test('sorts by reading with idle servers last, and turns around', () {
      final MonitorListView view = MonitorListView()..sortBy(MonitorSort.cpu);
      expect(view.apply(fleet(), const <String>{}).take(2), <String>[
        'survival',
        'lobby',
      ]);
      view.sortBy(MonitorSort.cpu);
      expect(view.apply(fleet(), const <String>{}).last, 'survival');
      view.sortBy(MonitorSort.name);
      expect(view.reversed, isFalse);
      expect(view.apply(fleet(), const <String>{}).first, 'creative');
      view.sortBy(MonitorSort.state);
      expect(view.apply(fleet(), const <String>{}), <String>[
        'lobby',
        'survival',
        'creative',
        'skyblock',
        'modded',
      ]);
    });
  });
}
