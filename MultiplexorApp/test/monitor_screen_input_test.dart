import 'dart:async';

import 'package:multiplexor/services/app_header.dart';
import 'package:multiplexor/services/instance_bulk.dart';
import 'package:multiplexor/services/monitor/console_log.dart';
import 'package:multiplexor/services/monitor/console_view.dart';
import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/metrics_sampler.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/monitor/monitor_layout.dart';
import 'package:multiplexor/services/monitor/monitor_modal.dart';
import 'package:multiplexor/services/monitor/monitor_operations.dart';
import 'package:multiplexor/services/monitor/monitor_screen.dart';
import 'package:multiplexor/services/monitor/server_console.dart';
import 'package:multiplexor/utils/terminal/clipboard.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

import 'support/monitor_fleet.dart';
import 'support/screen_harness.dart';

final class _Samples extends Fake implements MonitorMetricsSource {
  @override
  Future<void> sweep() async {}

  @override
  List<MetricSample> history(String instance) => const <MetricSample>[];

  @override
  MetricSample? latest(String instance) => null;

  @override
  Future<void> retain(Iterable<String> instances) async {}
}

final class _Console implements ServerConsole {
  _Console(int lines) {
    view.console.append(<String>[
      for (int line = 1; line <= lines; line++) 'line $line of output',
    ]);
  }

  @override
  final ConsoleView view = ConsoleView(console: ConsoleLog.live());

  @override
  String? get message => null;

  bool _changed = false;

  void write(String line) {
    view.console.append(<String>[line]);
    _changed = true;
  }

  @override
  Future<bool> poll() async {
    final bool changed = _changed;
    _changed = false;
    return changed;
  }

  @override
  void rest() {}
}

final class _Clipboard extends Clipboard {
  String text = '';

  @override
  Future<String?> copy(String text) async {
    this.text = text;
    return null;
  }
}

/// A running dashboard over [fleet] and what it asked for.
final class _Dashboard {
  _Dashboard({int columns = 120, int lines = 36, MonitorLayout? layout})
    : terminal = ScreenHarness(columns: columns, lines: lines),
      layout = layout ?? MonitorLayout();

  final ScreenHarness terminal;
  final MonitorLayout layout;
  final MonitorOperations operations = MonitorOperations();
  final List<String> calls = <String>[];
  final Map<String, _Console> consoles = <String, _Console>{
    'lobby': _Console(200),
    'survival': _Console(3),
    'creative': _Console(3),
    'skyblock': _Console(5),
  };
  final _Clipboard clipboard = _Clipboard();
  MonitorSnapshot snapshot = fleet();

  /// The view a workspace action is left for.
  AppTab? leftFor;

  /// The server whose actions fail.
  String? failing;

  /// Why every typed command is refused.
  String? refuse;

  Future<MonitorResult> run(
    Future<void> Function(ScreenHarness terminal) body,
  ) => terminal.run(() async {
    final MonitorScreen screen = MonitorScreen(
      sampler: _Samples(),
      theme: MonitorTheme.plain(),
      layout: layout,
      clipboard: clipboard,
      loadSnapshot: () async => snapshot,
      suspend: (Future<void> Function() flow) => flow(),
      operations: operations,
      runCommand: (String id, MonitorCommand command) async {
        calls.add('${command.name} $id');
        if (id == failing) throw StateError('$id did not answer');
        return 'Did ${command.name} $id';
      },
      instanceAction: (String id, InstanceModalAction action) async =>
          calls.add('card ${action.name} $id'),
      workspaceAction: (WorkspaceModalAction action, String? _) async {
        calls.add('workspace ${action.name}');
        return leftFor;
      },
      bulkAction:
          (
            List<String> ids,
            InstanceBulkAction action,
            MonitorSnapshot _,
          ) async => calls.add('bulk ${action.name} ${ids.join(',')}'),
      sendCommand: (String id, String command) async {
        if (refuse case final String reason) throw StateError(reason);
        calls.add('send $id $command');
      },
      openConsole: (String id) => consoles[id],
    );
    MonitorResult? result;
    final Future<void> done = screen.run().then(
      (MonitorResult value) => result = value,
    );
    try {
      await terminal.shows('lobby');
      await body(terminal);
    } finally {
      terminal.close();
      await done;
    }
    return result!;
  });
}

const String _up = '\x1b[A';
const String _down = '\x1b[B';
const String _right = '\x1b[C';
const String _left = '\x1b[D';
const String _pageUp = '\x1b[5~';
const String _pageDown = '\x1b[6~';
const String _home = '\x1b[H';
const String _end = '\x1b[F';
const String _delete = '\x1b[3~';
const String _shiftDown = '\x1b[1;2B';
const String _altDown = '\x1b[1;3B';
const String _enter = '\r';
const String _tab = '\t';
const String _space = ' ';
const String _escape = '\x1b';
const String _ctrlF = '\x06';
const String _ctrlK = '\x0b';
const String _ctrlO = '\x0f';

String _wheel(int row, int column, {required bool up}) =>
    '\x1b[<${up ? 64 : 65};$column;${row}M';

/// The newest numbered line the console shows.
String _lastLine(ScreenHarness terminal) =>
    RegExp(r'line \d+ of output').allMatches(terminal.screen).last[0]!;

void main() {
  group('console', () {
    test('page keys scroll a log preview without leaving the list', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.shows('line 200 of output');
        await terminal.press(_pageUp);
        expect(terminal.screen, isNot(contains('line 200 of output')));
        final String last = _lastLine(terminal);

        await terminal.press(_down);
        expect(terminal.row('survival'), contains('>'));
        await terminal.press(_up);
        // Coming back finds the console where it was left.
        expect(_lastLine(terminal), last);

        await terminal.press(_pageDown);
        expect(terminal.screen, contains('line 200 of output'));
      });
    });

    test('the wheel scrolls the console and moves the focus over the '
        'list', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.shows('line 200 of output');
        final (int row, int column) = terminal.find('line 198 of output');
        await terminal.press(_wheel(row, column, up: true));
        expect(terminal.screen, contains('line 197 of output'));
        expect(terminal.screen, isNot(contains('line 198 of output')));
        expect(terminal.row('lobby'), contains('>'));

        final (int listRow, int listColumn) = terminal.find('lobby');
        await terminal.press(_wheel(listRow, listColumn, up: false));
        expect(terminal.row('survival'), contains('>'));
      });
    });

    test('new output keeps a scrolled console in place', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.shows('line 200 of output');
        await terminal.press(_pageUp);
        final String last = _lastLine(terminal);
        dashboard.consoles['lobby']!.write('a player joined');
        await Future<void>.delayed(const Duration(milliseconds: 400));
        expect(_lastLine(terminal), last);
        expect(terminal.screen, isNot(contains('a player joined')));

        await terminal.press(_right + _end);
        await terminal.shows('a player joined');
      });
    });

    test('typing sends a command and history brings it back', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('${_right}say hello$_enter');
        expect(dashboard.calls, <String>['send lobby say hello']);
        expect(terminal.screen, isNot(contains('say hello')));

        await terminal.press(_up);
        expect(terminal.screen, contains('say hello'));
        await terminal.press(_enter);
        expect(dashboard.calls, <String>[
          'send lobby say hello',
          'send lobby say hello',
        ]);
      });
    });

    test('one command reaches every checked server that runs', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('a${_right}save-all$_enter');
        await terminal.shows('Sent save-all to 3 servers');
        expect(dashboard.calls.toSet(), <String>{
          'send lobby save-all',
          'send survival save-all',
          'send creative save-all',
        });
      });
    });

    test('a refused command names the server', () async {
      final _Dashboard dashboard = _Dashboard()..refuse = 'no pane';
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('${_right}list$_enter');
        await terminal.shows('Failed · lobby: no pane');
        await terminal.press(_escape);
        await terminal.press('e');
        await terminal.shows('Activity');
        expect(terminal.screen, contains('lobby: no pane'));
      });
    });

    test('a stopped server says so instead of losing the command', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('$_down$_down$_down${_right}list$_enter');
        await terminal.shows('skyblock is not running');
        expect(dashboard.calls, isEmpty);
      });
    });

    test('find moves to a match and escape returns to typing', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('${_ctrlF}line 42 of');
        await terminal.shows('line 42 of output');
        await terminal.press(_escape);
        await terminal.press('list$_enter');
        expect(dashboard.calls, <String>['send lobby list']);
      });
    });

    test('Tab steps through the console tabs', () async {
      final _Dashboard dashboard = _Dashboard();
      dashboard.consoles['lobby']!.write('[12:00:00 WARN]: low memory');
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.shows('low memory');
        await terminal.press(_right + _tab);
        expect(terminal.screen, contains('low memory'));
        expect(terminal.screen, isNot(contains('line 200 of output')));
      });
    });

    test('Ctrl+O gives the console the whole screen and back', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.shows('line 200 of output');
        await terminal.press(_ctrlO);
        expect(terminal.screen, contains('line 180 of output'));
        expect(terminal.screen, isNot(contains('survival')));
        await terminal.press(_escape);
        expect(terminal.screen, contains('survival'));
      });
    });

    test('dragging copies the lines under it', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.shows('line 200 of output');
        final (int from, int column) = terminal.find('line 197 of output');
        await terminal.press(
          '\x1b[<0;$column;${from}M'
          '\x1b[<32;${column + 4};${from + 1}M'
          '\x1b[<32;${column + 6};${from + 2}M'
          '\x1b[<0;${column + 6};${from + 2}m',
        );
        await terminal.shows('Copied 3 lines');
        expect(
          dashboard.clipboard.text,
          'line 197 of output\nline 198 of output\nline 199 of output',
        );
      });
    });

    test('Alt+arrows change the server while typing', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('$_right${_altDown}list$_enter');
        expect(dashboard.calls, <String>['send survival list']);
      });
    });

    test('left on an empty prompt gives the keys back to the list', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('$_right${_left}j');
        expect(terminal.row('survival'), contains('>'));
        expect(dashboard.calls, isEmpty);
      });
    });
  });

  group('many servers', () {
    test('s starts every checked server that is stopped', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('as');
        expect(dashboard.calls, <String>['bulk start skyblock,modded']);
      });
    });

    test('S stops the checked servers and asks nothing', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('vvS');
        expect(dashboard.calls, <String>['bulk stop lobby,survival']);
      });
    });

    test('a key on one server runs its command', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('S');
        await terminal.shows('Did stop lobby');
        expect(dashboard.calls, <String>['stop lobby']);
      });
    });

    test('Enter on a server being copied offers to stop the copy', () async {
      final _Dashboard dashboard = _Dashboard();
      final Completer<String> copy = Completer<String>();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.shows('lobby');
        dashboard.operations.startBatch(
          <String, String>{'lobby': 'COPYING 40%'},
          (_) => copy.future,
          stop: () => copy.complete('Stopped copying lobby'),
        );
        await terminal.shows('COPYING 40%');
        await terminal.press(_enter);
        expect(terminal.screen, contains('Stop copying'));
        await terminal.press(_enter);
        await terminal.shows('Stopped copying lobby');
        expect(dashboard.operations.busy, isFalse);
      });
    });

    test('a checked server being copied still offers to stop it', () async {
      final _Dashboard dashboard = _Dashboard();
      final Completer<String> copy = Completer<String>();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('a');
        dashboard.operations.startBatch(
          <String, String>{'lobby': 'COPYING 40%'},
          (_) => copy.future,
          stop: () => copy.complete('Stopped copying lobby'),
        );
        await terminal.shows('COPYING 40%');
        await terminal.press(_enter);
        expect(terminal.screen, contains('Stop copying'));
        await terminal.press(_enter);
        await terminal.shows('Stopped copying lobby');
      });
    });

    test('Enter does nothing on a server that is only busy', () async {
      final _Dashboard dashboard = _Dashboard();
      final Completer<String> work = Completer<String>();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.shows('lobby');
        expect(terminal.screen, contains('Actions'));
        dashboard.operations.startBatch(<String, String>{
          'lobby': 'STOPPING',
        }, (_) => work.future);
        await terminal.shows('STOPPING');
        await terminal.shows('Details');
        await terminal.press(_enter);
        expect(terminal.screen, isNot(contains('Make primary')));
        work.complete('Stopped lobby');
      });
    });

    test('delete names the servers and waits for yes', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('a$_delete');
        await terminal.shows('Delete 5 servers');
        expect(dashboard.calls, isEmpty);

        await terminal.press('n');
        expect(terminal.screen, isNot(contains('Delete 5 servers')));
        expect(dashboard.calls, isEmpty);

        await terminal.press('$_delete$_enter');
        expect(dashboard.calls, <String>[
          'bulk delete lobby,survival,creative,skyblock,modded',
        ]);
      });
    });

    test('Shift with an arrow checks what it passes', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('$_shiftDown$_shiftDown');
        expect(terminal.screen, contains('3 checked'));
        await terminal.press('i');
        expect(terminal.screen, contains('2 checked'));
        await terminal.press('x');
        expect(terminal.screen, isNot(contains(' checked')));
      });
    });

    test('b lists what the checked servers can do, with counts', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('ab');
        await terminal.shows('5 servers');
        expect(terminal.screen, contains(RegExp('Start +2 +s')));
        expect(terminal.screen, contains(RegExp('Stop +3 +S')));
        expect(terminal.screen, contains(RegExp('Delete +5 +Del')));
        await terminal.press('b');
        expect(dashboard.calls.single, startsWith('bulk backup '));
      });
    });

    test('force stopping several asks once', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('aX');
        await terminal.shows('Force stop 3 servers');
        await terminal.press('y');
        expect(dashboard.calls, <String>[
          'bulk forceStop lobby,survival,creative',
        ]);
      });
    });

    test('a failure stays on screen over later successes', () async {
      final _Dashboard dashboard = _Dashboard()..failing = 'lobby';
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('S');
        await terminal.shows('Failed');
        await terminal.press('${_down}S');
        await terminal.until(
          () => dashboard.layout.activity.lines.length == 2,
          reason: 'Both reports',
        );
        expect(terminal.screen, contains('Failed'));
      });
    });
  });

  group('slash commands', () {
    test('/stop takes names and patterns', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('/stop survival$_enter');
        expect(dashboard.calls, <String>['stop survival']);
        dashboard.calls.clear();
        await terminal.press('/start all$_enter');
        expect(dashboard.calls, <String>['bulk start skyblock,modded']);
      });
    });

    test('suggestions narrow while typing and take a click', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('/pro');
        await terminal.shows('/projects');
        await terminal.press('');
        terminal.click('/projects');
        await terminal.settled();
        expect(dashboard.calls, <String>['workspace projects']);
      });
    });

    test('a Minecraft command typed with its slash reaches the '
        'server', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('$_right/gamemode creative Ann$_enter');
        expect(dashboard.calls, <String>['send lobby gamemode creative Ann']);
      });
    });

    test('an unknown command is named', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('/frobnicate$_enter');
        await terminal.shows('Unknown command /frobnicate');
      });
    });

    test('/quit leaves', () async {
      final _Dashboard dashboard = _Dashboard();
      final MonitorResult result = await dashboard.run(
        (ScreenHarness terminal) async => terminal.type('/quit$_enter'),
      );
      expect(result, isA<MonitorQuit>());
    });
  });

  group('list', () {
    test('a filter narrows as it is typed and escape clears it', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('fsky');
        expect(terminal.screen, contains('skyblock'));
        expect(terminal.screen, isNot(contains('survival')));
        await terminal.press(_enter);
        await terminal.press('s');
        expect(dashboard.calls, <String>['start skyblock']);
        await terminal.press(_escape);
        expect(terminal.screen, contains('survival'));
      });
    });

    test('a filter goes away with the last server it matched', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('fsky$_enter');
        expect(terminal.screen, isNot(contains('survival')));
        dashboard.snapshot = fleet(without: 'skyblock');
        await terminal.shows('survival');
        expect(terminal.screen, isNot(contains('skyblock')));

        await terminal.press('fnothing$_enter');
        await terminal.settled();
        expect(terminal.screen, contains('No server matches'));
      });
    });

    test('a click on a column head sorts and a second reverses', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        terminal.click('Memory');
        await terminal.settled();
        expect(
          terminal.find('survival').$1,
          lessThan(terminal.find('lobby').$1),
        );
        terminal.click('Memory');
        await terminal.settled();
        expect(
          terminal.find('survival').$1,
          greaterThan(terminal.find('lobby').$1),
        );
      });
    });

    test('focus follows its server through a sort', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press(_down);
        await terminal.press('o');
        await terminal.shows('Reverse');
        await terminal.press('$_down${_enter}S');
        expect(dashboard.calls, <String>['stop survival']);
      });
    });

    test('Home and End reach both ends', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press(_end);
        expect(terminal.row('modded'), contains('>'));
        await terminal.press(_home);
        expect(terminal.row('lobby'), contains('>'));
      });
    });

    test('a checkbox click checks and a row click only focuses', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        final (int row, int _) = terminal.find('survival');
        final int box = terminal.rows[row - 1].indexOf('[ ]') + 2;
        terminal.type('\x1b[<0;$box;${row}M\x1b[<0;$box;${row}m');
        await terminal.settled();
        expect(terminal.screen, contains('1 checked'));
        terminal.click('creative');
        await terminal.settled();
        expect(terminal.row('creative'), contains('>'));
        expect(terminal.screen, contains('1 checked'));
      });
    });

    test('what the owner chose survives a new session', () async {
      final MonitorLayout layout = MonitorLayout();
      await _Dashboard(layout: layout).run((ScreenHarness terminal) async {
        await terminal.press('h');
        expect(terminal.screen, isNot(contains('skyblock')));
      });
      expect(layout.listHidden, isTrue);
    });
  });

  group('menus', () {
    test('a header button drops its menu and a click outside closes', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        terminal.click('View');
        await terminal.shows('Full-size console');
        expect(terminal.screen, contains('Chart range'));
        terminal.click('line 200');
        await terminal.hides('Full-size console');
        expect(dashboard.calls, isEmpty);
        expect(dashboard.layout.listHidden, isFalse);
      });
    });

    test('the open header menu follows the pointer and the arrows', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        terminal.click('View');
        await terminal.shows('Full-size console');
        terminal.point('Workspace');
        await terminal.shows('Create many');
        expect(terminal.screen, isNot(contains('Full-size console')));
        await terminal.press(_left);
        await terminal.shows('Full-size console');
        await terminal.press(_right);
        await terminal.shows('Create many');
      });
    });

    test('a second press on its button closes the menu', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        terminal.click('View');
        await terminal.shows('Full-size console');
        terminal.click('View');
        await terminal.hides('Full-size console');
      });
    });

    test('a menu row runs like its key', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        terminal.click('View');
        await terminal.shows('Server list');
        terminal.click('Server list');
        await terminal.until(() => dashboard.layout.listHidden);
        await terminal.press('wP');
        expect(dashboard.calls.single, startsWith('workspace '));
      });
    });

    test('right click on a server opens its menu and acts on it', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        terminal.rightClick('survival');
        await terminal.shows('Copy name');
        expect(terminal.row('survival'), contains('>'));
        terminal.click('Restart');
        await terminal.until(() => dashboard.calls.isNotEmpty);
        expect(dashboard.calls, <String>['restart survival']);
      });
    });

    test('right click on one of several checked servers acts on all', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('vv');
        terminal.rightClick('lobby');
        await terminal.shows('Copy names');
        terminal.click('Copy names');
        await terminal.until(() => dashboard.clipboard.text.isNotEmpty);
        expect(dashboard.clipboard.text, 'lobby\nsurvival');
      });
    });

    test('m opens the menu of the focused server', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('${_down}m');
        await terminal.shows('Copy name');
        await terminal.press('v');
        expect(terminal.screen, contains('1 checked'));
      });
    });

    test('the menu goes with its server', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('${_down}m');
        await terminal.shows('Copy name');
        dashboard.snapshot = fleet(without: 'survival');
        await terminal.hides('Copy name');
        expect(terminal.screen, isNot(contains('survival')));
      });
    });

    test('the console options sit behind its own button', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        terminal.click('Options');
        await terminal.shows('Copy what is shown');
        final bool wrap = dashboard.layout.wrap;
        terminal.click('Wrap');
        await terminal.until(() => dashboard.layout.wrap != wrap);
      });
    });
  });

  group('tabs', () {
    test('Tab, the digits and a click move between the views', () async {
      for (final String keys in <String>['\t', '2']) {
        final MonitorResult result = await _Dashboard().run(
          (ScreenHarness terminal) async => terminal.type(keys),
        );
        expect(result, isA<MonitorSwitchView>());
      }
      final MonitorResult clicked = await _Dashboard().run(
        (ScreenHarness terminal) async => terminal.click('Remote'),
      );
      expect(clicked, isA<MonitorSwitchView>());
    });

    test('Projects can be left straight for another view', () async {
      final _Dashboard dashboard = _Dashboard()..leftFor = AppTab.remote;
      final MonitorResult result = await dashboard.run(
        (ScreenHarness terminal) async => terminal.type('3'),
      );
      expect(result, isA<MonitorSwitchView>());
      expect(dashboard.calls, <String>['workspace projects']);
    });

    test('leaving Projects for the view it was opened from stays', () async {
      final _Dashboard dashboard = _Dashboard()..leftFor = AppTab.local;
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('3');
        expect(dashboard.calls, <String>['workspace projects']);
        expect(terminal.screen, contains('survival'));
      });
    });
  });

  group('the server view', () {
    test('its buttons open menus and lead back', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('d');
        await terminal.shows('Actions');
        terminal.click('Actions');
        await terminal.shows('Copy name');
        await terminal.press(_escape);
        await terminal.hides('Copy name');
        terminal.click('15m');
        await terminal.shows('Chart range');
        await terminal.press(_escape);
        terminal.click('Back');
        await terminal.shows('New');
      });
    });

    test('m drops the menu under its button', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('d');
        await terminal.press('m');
        await terminal.shows('Copy name');
        final (int row, int column) = terminal.find('Copy name');
        final (int top, int start) = terminal.find('Actions');
        expect(row, greaterThan(top));
        expect(column, greaterThan(start - 40));
      });
    });

    test('typing has a row of its own over the key hints', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('d');
        await terminal.press(_right);
        terminal.type('list');
        await terminal.shows('❯ list');
        expect(terminal.rows[terminal.rows.length - 2], contains('❯ list'));
        expect(terminal.rows.last, contains('Esc Done'));
        await terminal.press('\x15');
        terminal.click('Ctrl+F');
        await terminal.shows('Next match');
        expect(terminal.rows.last, contains('Next match'));
      });
    });

    test('the arrows in the footer change the server', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('d');
        await terminal.shows('Next');
        final String before = terminal.rows.first;
        terminal.click('Next');
        await terminal.until(() => terminal.rows.first != before);
      });
    });
  });

  group('the pointer', () {
    test('lights what it is over and redraws only when that changes', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        final int before = terminal.raw.length;
        terminal.point('line 199');
        await terminal.settled();
        terminal.point('line 200');
        await terminal.settled();
        expect(terminal.raw.length, before);
      });
    });
  });

  group('leaving', () {
    test('escape undoes one thing at a time, then quits', () async {
      final _Dashboard dashboard = _Dashboard();
      final MonitorResult result = await dashboard.run((
        ScreenHarness terminal,
      ) async {
        await terminal.press('fsur$_enter');
        await terminal.press('v');
        expect(terminal.screen, contains('1 checked'));
        await terminal.press(_escape);
        expect(terminal.screen, isNot(contains(' checked')));
        expect(terminal.screen, isNot(contains('lobby')));
        await terminal.press(_escape);
        expect(terminal.screen, contains('lobby'));
        await terminal.press(_escape);
        expect(terminal.screen, contains('Press q to quit'));
        terminal.type('q');
      });
      expect(result, isA<MonitorQuit>());
    });

    test('the command search runs what it finds', () async {
      final _Dashboard dashboard = _Dashboard();
      await dashboard.run((ScreenHarness terminal) async {
        await terminal.press('${_ctrlK}skyblock$_enter');
        expect(terminal.row('skyblock'), contains('>'));
        await terminal.press(_space);
        expect(dashboard.calls, <String>['makeActive skyblock']);
      });
    });
  });
}
