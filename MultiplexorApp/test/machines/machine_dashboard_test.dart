import 'dart:async';

import 'package:multiplexor/models/build_version_catalog.dart';
import 'package:multiplexor/services/instance_bulk.dart';
import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/metrics_sampler.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/monitor/monitor_hitbox.dart';
import 'package:multiplexor/services/monitor/monitor_layout.dart';
import 'package:multiplexor/services/monitor/monitor_list_view.dart';
import 'package:multiplexor/services/monitor/monitor_modal.dart';
import 'package:multiplexor/services/monitor/monitor_model.dart';
import 'package:multiplexor/services/monitor/monitor_operations.dart';
import 'package:multiplexor/services/monitor/monitor_prompt.dart';
import 'package:multiplexor/services/monitor/monitor_screen.dart';
import 'package:multiplexor/services/monitor/monitor_selection.dart';
import 'package:multiplexor/services/monitor/monitor_slash.dart';
import 'package:multiplexor/services/monitor/new_server_dialog.dart';
import 'package:multiplexor/services/runtime_state.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

import '../support/monitor_fleet.dart';
import '../support/screen_harness.dart';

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

MonitorFrame _frame(
  MonitorSnapshot snapshot, {
  int columns = 120,
  int lines = 40,
  String? focus,
  MonitorListView? list,
}) => buildMonitorFrame(
  snapshot: snapshot,
  selectedIndex: focus == null ? 0 : snapshot.instances.indexOf(focus),
  frame: -1,
  columns: columns,
  lines: lines,
  theme: MonitorTheme.plain(),
  range: const Duration(minutes: 15),
  now: fleetTime,
  clockNow: fleetTime,
  interactive: true,
  controls: MonitorControls(prompt: MonitorPrompt(), list: list),
);

List<String> _text(MonitorFrame frame) => frame.rows.map(Ansi.strip).toList();

int _rowOf(List<String> rows, Pattern text) =>
    rows.indexWhere((String row) => row.contains(text));

void main() {
  group('the list', () {
    for (final (int columns, int lines) in const <(int, int)>[
      (72, 24),
      (120, 40),
      (200, 60),
    ]) {
      test('has a heading per machine at $columns×$lines', () {
        final MonitorFrame frame = _frame(
          machineFleet(),
          columns: columns,
          lines: lines,
        );
        final List<String> rows = _text(frame);
        final int here = _rowOf(rows, RegExp(r'This Mac +1/2 up'));
        final int pc = _rowOf(rows, RegExp(r'PC +1/2 up'));
        final int ohio = _rowOf(rows, RegExp(r'Ohio box +offline'));
        expect(here, greaterThan(0));
        expect(rows[here + 1], contains('lobby'));
        expect(rows[here + 2], contains('arena'));
        expect(pc, here + 3);
        expect(rows[pc + 1], contains('lobby'));
        expect(rows[pc + 1], isNot(contains('on PC')));
        expect(rows[pc + 2], contains('modded'));
        expect(ohio, pc + 3);
        expect(rows[ohio], contains('Connection time'));
        for (final String row in rows) {
          expect(Ansi.visibleLength(row), lessThanOrEqualTo(columns));
        }
        final MonitorHitbox heading = frame.hitboxes.firstWhere(
          (MonitorHitbox box) => box.id == '${machineHitPrefix}pc',
        );
        expect(heading.row, pc);
      });
    }

    test('an offline machine keeps its rows without live readings', () {
      final List<String> rows = _text(_frame(machineFleet()));
      final String row = rows[_rowOf(rows, 'survival')];
      expect(row, contains('offline'));
      expect(row, contains('25565'));
      expect(row, contains('26.3'));
      expect(row, isNot(contains('9/20')));
      expect(row, isNot(contains('40')));
    });

    test('a server on an offline machine says why nothing can be done', () {
      final List<String> rows = _text(
        _frame(machineFleet(), focus: 'ohio:plugin/survival'),
      );
      expect(rows.join('\n'), contains('BLOCKED: Ohio box is offline'));
      expect(rows.join('\n'), isNot(contains('Waiting for the first')));
    });

    test('no headings without added machines', () {
      final List<String> rows = _text(_frame(fleet()));
      expect(rows.join('\n'), isNot(contains('This Mac')));
    });

    test('scrolls with its headings and keeps the focus on screen', () {
      final MonitorSnapshot snapshot = machineFleet();
      final MonitorListView view = MonitorListView();
      for (final String id in <String>[
        ...snapshot.instances,
        ...snapshot.instances.reversed,
      ]) {
        final List<String> rows = _text(
          _frame(snapshot, columns: 76, lines: 18, focus: id, list: view),
        );
        expect(
          rows.where((String row) => row.contains('> [ ]')).single,
          contains(snapshot.nameFor(id)),
          reason: id,
        );
      }
      expect(view.top, 0);
    });

    test('names the machine once its heading scrolled away', () {
      final MonitorListView view = MonitorListView();
      List<String> at(String id) {
        final List<String> rows = _text(
          _frame(machineFleet(), columns: 76, lines: 18, focus: id, list: view),
        );
        final int header = _rowOf(rows, 'State');
        return rows.sublist(header, header + 2);
      }

      expect(at('plugin/lobby').first, contains('Server'));
      final List<String> scrolled = at('ohio:plugin/survival');
      expect(scrolled.last, contains('arena'));
      expect(scrolled.first, contains('This Mac'));
      expect(scrolled.first, isNot(contains('Server')));
    });

    test('sorts inside each machine', () {
      final MonitorListView view = MonitorListView()..sortBy(MonitorSort.name);
      expect(view.apply(machineFleet(), const <String>{}), <String>[
        'plugin/arena',
        'plugin/lobby',
        'pc:plugin/lobby',
        'pc:fabric/modded',
        'ohio:plugin/survival',
      ]);
      view.sortBy(MonitorSort.name);
      expect(view.apply(machineFleet(), const <String>{}).take(3), <String>[
        'plugin/lobby',
        'plugin/arena',
        'pc:fabric/modded',
      ]);
    });

    test('the filter finds a machine and hides empty ones', () {
      final MonitorListView view = MonitorListView()..filter = 'ohio';
      final MonitorSnapshot all = machineFleet();
      final List<String> shown = view.apply(all, const <String>{});
      expect(shown, <String>['ohio:plugin/survival']);
      final String text = _text(
        _frame(all.listing(shown), list: view),
      ).join('\n');
      expect(text, contains('Ohio box'));
      expect(text, isNot(contains('This Mac')));
    });
  });

  group('commands', () {
    List<String> targets(String text) => slashTargets(
      text,
      snapshot: machineFleet(),
      checked: const <String>{},
      focused: 'plugin/lobby',
    );

    test('a name on two machines means the one here', () {
      expect(targets('lobby'), <String>['plugin/lobby']);
      expect(targets('pc:lobby'), <String>['pc:plugin/lobby']);
      expect(targets('pc:modded'), <String>['pc:fabric/modded']);
    });

    test('a plain name never reaches another machine', () {
      expect(() => targets('modded'), throwsFormatException);
    });

    test('a machine stands for its servers', () {
      expect(targets('pc'), <String>['pc:plugin/lobby', 'pc:fabric/modded']);
      expect(targets('ohio'), <String>['ohio:plugin/survival']);
    });

    test('nothing starts or stops on a machine that is offline', () {
      for (final InstanceBulkAction action in InstanceBulkAction.values) {
        expect(
          monitorBulkEligible(machineFleet(), 'ohio:plugin/survival', action),
          isFalse,
          reason: action.name,
        );
      }
    });
  });

  group('the server card', () {
    Iterable<String> labels({bool elsewhere = false, bool blocked = false}) =>
        instanceMenuSections(
              remote: false,
              latest: machineFleet().latestFor('pc:fabric/modded'),
              elsewhere: elsewhere,
              blocked: blocked,
            )
            .expand((MenuSection section) => section.buttons)
            .where((button) => button.enabled)
            .map((button) => button.label);

    test('leaves out what only works on this computer', () {
      expect(labels(), containsAll(<String>['Folder', 'Push to remote']));
      expect(labels(elsewhere: true), isNot(contains('Folder')));
      expect(labels(elsewhere: true), isNot(contains('Push to remote')));
      expect(labels(elsewhere: true), contains('Start'));
    });

    test('offers the copy once there is a machine and the server is off', () {
      List<String> copy(RuntimeState state, {bool machines = true}) => <String>[
        for (final MenuSection section in instanceMenuSections(
          remote: false,
          latest: MetricSample(
            ts: DateTime.utc(2026, 12, 24),
            instance: 'plugin/lobby',
            state: state,
          ),
          machines: machines,
        ))
          for (final button in section.buttons)
            if (button.label == 'Copy to machine')
              button.enabled ? 'offered' : 'dimmed',
      ];
      expect(copy(RuntimeState.stopped), <String>['offered']);
      expect(copy(RuntimeState.running), <String>['dimmed']);
      expect(copy(RuntimeState.stopped, machines: false), isEmpty);
    });

    test('offers nothing while its machine is offline', () {
      expect(labels(elsewhere: true, blocked: true), isEmpty);
    });
  });

  group('the screen', () {
    late List<String> calls;
    Completer<void>? connecting;
    late ScreenHarness terminal;

    Future<void> run(Future<void> Function() body) => terminal.run(() async {
      NewServerDialog dialog(
        void Function() redraw, {
        String? place,
        String? type,
      }) {
        calls.add('dialog ${place ?? 'local'} ${type ?? '-'}');
        return NewServerDialog(
          platforms: <ServerPlatform>[
            (type: 'paper', label: 'Paper', content: 'Plugins'),
            (type: 'fabric', label: 'Fabric', content: 'Mods'),
          ],
          places: const <ServerPlace>[
            (id: null, name: 'This Mac', online: true),
            (id: 'pc', name: 'PC', online: true),
            (id: 'ohio', name: 'Ohio box', online: false),
          ],
          place: place,
          initialType: type,
          loadAges: () async => const <String, Duration?>{},
          loadVersions: (String type) async => BuildVersionCatalog(
            type: type,
            supported: const <String>['26.3'],
            latest: '26.3',
            cache: const [],
          ),
          validName: (String name) => name.isNotEmpty,
          validVersion: (String version) => version.contains('.'),
          create: (ServerDraft draft) async =>
              calls.add('create ${draft.name} on ${place ?? 'local'}'),
          redraw: redraw,
        );
      }

      final MonitorScreen screen = MonitorScreen(
        sampler: _Samples(),
        theme: MonitorTheme.plain(),
        layout: MonitorLayout(),
        loadSnapshot: () async => machineFleet(),
        suspend: (Future<void> Function() flow) => flow(),
        operations: MonitorOperations(),
        runCommand: (String id, MonitorCommand command) async {
          calls.add('${command.name} $id');
          return 'Done';
        },
        instanceAction: (String id, InstanceModalAction action) async =>
            calls.add('card ${action.name} $id'),
        workspaceAction: (WorkspaceModalAction action, String? _) async => null,
        bulkAction:
            (
              List<String> ids,
              InstanceBulkAction action,
              MonitorSnapshot _,
            ) async => calls.add('bulk ${action.name} ${ids.join(',')}'),
        sendCommand: (String id, String command) async =>
            calls.add('send $id $command'),
        newServerDialog: dialog,
        machineAction: (MachineAction action, String machine) async {
          calls.add('machine ${action.name} $machine');
          await connecting?.future;
        },
      );
      final Future<void> done = screen.run();
      try {
        await terminal.shows('Ohio box');
        await body();
      } finally {
        terminal.close();
        await done;
      }
    });

    setUp(() {
      connecting = null;
      calls = <String>[];
      terminal = ScreenHarness();
    });

    test('a heading opens the menu of its machine', () async {
      await run(() async {
        terminal.click('Ohio box');
        await terminal.shows('Connect now');
        terminal.click('Connect now');
        await terminal.until(() => calls.isNotEmpty);
        expect(calls, <String>['machine connect ohio']);
      });
    });

    test(
      'connecting leaves the dashboard usable and says why it fails',
      () async {
        connecting = Completer<void>();
        await run(() async {
          terminal.click('Ohio box');
          await terminal.shows('Connect now');
          terminal.click('Connect now');
          await terminal.until(() => calls.isNotEmpty);
          await terminal.press('w');
          await terminal.shows('Add machine');
          await terminal.press('\x1b');
          connecting!.completeError(StateError('No route to host'));
          await terminal.shows('No route to host');
        });
      },
    );

    test('an online machine needs no connecting', () async {
      await run(() async {
        terminal.rightClick('PC ');
        await terminal.shows('Update Multiplexor');
        expect(terminal.screen, isNot(contains('Connect now')));
        terminal.click('Remove');
        await terminal.until(() => calls.isNotEmpty);
        expect(calls, <String>['machine remove pc']);
      });
    });

    test('the workspace menu lists the machines and adds one', () async {
      await run(() async {
        await terminal.press('w');
        await terminal.shows('Add machine');
        expect('This Mac'.allMatches(terminal.screen), hasLength(1));
        terminal.click('Add machine');
        await terminal.until(() => calls.isNotEmpty);
        expect(calls, <String>['machine add ']);
      });
    });

    test('a new server goes to the machine in focus', () async {
      await run(() async {
        await terminal.press('\x1b[B\x1b[Bn');
        await terminal.shows('New server');
        expect(calls, <String>['dialog pc -']);
        expect(terminal.screen, contains('PC'));
      });
    });

    test('a machine that is offline is not offered for it', () async {
      await run(() async {
        await terminal.press('\x1b[B\x1b[B\x1b[B\x1b[Bn');
        await terminal.shows('New server');
        expect(calls, <String>['dialog local -']);
      });
    });

    test('another machine can be picked in the card', () async {
      await run(() async {
        await terminal.press('n');
        await terminal.shows('Machine');
        await terminal.press('m');
        await terminal.shows('offline');
        await terminal.press('\x1b[B\r');
        await terminal.until(() => calls.length > 1);
        expect(calls, <String>['dialog local -', 'dialog pc paper']);
      });
    });

    test('an action on an offline machine says why it cannot run', () async {
      await run(() async {
        await terminal.press('\x1b[B\x1b[B\x1b[B\x1b[BS');
        await terminal.shows('Ohio box is offline');
        expect(calls, isEmpty);
      });
    });
  });
}
