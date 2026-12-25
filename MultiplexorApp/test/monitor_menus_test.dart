import 'package:multiplexor/services/monitor/console_log.dart';
import 'package:multiplexor/services/monitor/console_view.dart';
import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/monitor/monitor_hitbox.dart';
import 'package:multiplexor/services/monitor/monitor_keymap.dart';
import 'package:multiplexor/services/monitor/monitor_layout.dart';
import 'package:multiplexor/services/monitor/monitor_list_view.dart';
import 'package:multiplexor/services/monitor/monitor_menus.dart';
import 'package:multiplexor/services/monitor/monitor_modal.dart';
import 'package:multiplexor/services/instance_bulk.dart';
import 'package:multiplexor/services/runtime_state.dart';
import 'package:multiplexor/services/space_menu.dart';
import 'package:multiplexor/utils/terminal/popup_menu.dart';
import 'package:multiplexor/utils/terminal/space.dart';
import 'package:test/test.dart';

MetricSample _sample(RuntimeState state) => MetricSample(
  ts: DateTime.utc(2026, 12, 23),
  instance: 'lobby',
  state: state,
);

List<PopupItem> _server({
  RuntimeState state = RuntimeState.running,
  bool remote = false,
  bool locked = false,
  bool blocked = false,
  bool busy = false,
  bool? checked = false,
}) => serverMenuItems(
  latest: _sample(state),
  remote: remote,
  locked: locked,
  isolated: false,
  blocked: blocked,
  busy: busy,
  checked: checked,
);

Iterable<PopupItem> _all(List<PopupItem> items) sync* {
  for (final PopupItem item in items) {
    if (item.separator) continue;
    if (item.children.isEmpty) {
      yield item;
    } else {
      yield* _all(item.children);
    }
  }
}

PopupItem _item(List<PopupItem> items, String label) =>
    _all(items).firstWhere((PopupItem item) => item.label == label);

void main() {
  group('server menu', () {
    test('a server being copied can stop that', () {
      final PopupItem stop = _item(
        serverMenuItems(
          latest: _sample(RuntimeState.stopped),
          remote: false,
          locked: false,
          isolated: false,
          blocked: false,
          busy: true,
          stoppable: true,
          checked: false,
        ),
        'Stop copying',
      );
      expect(stop.enabled, isTrue);
      expect(stop.id, stopCopyHitId);
      expect(
        _all(_server(busy: true)).map((PopupItem item) => item.label),
        isNot(contains('Stop copying')),
      );
    });

    test('a server with a command under way offers no second one', () {
      final List<PopupItem> items = _server(busy: true);
      expect(_item(items, 'Stop').enabled, isFalse);
      expect(_item(items, 'Stop').value, 'busy');
      expect(_item(items, 'Copy name').enabled, isTrue);
    });

    test('on the server\'s own view it cannot be opened or checked', () {
      final Iterable<String> labels = _all(
        _server(checked: null),
      ).map((PopupItem item) => item.label);
      expect(labels, contains('Stop'));
      expect(labels, isNot(contains('Details')));
      expect(labels, isNot(contains('Check')));
    });

    test('runs first, groups in submenus, danger last', () {
      final List<PopupItem> items = _server();
      expect(items.take(3).map((PopupItem item) => item.label), <String>[
        'Console',
        'Restart',
        'Stop',
      ]);
      expect(
        <String>[
          for (final PopupItem item in items)
            if (item.children.isNotEmpty) item.label,
        ],
        <String>['Configure', 'Files'],
      );
      expect(items.last.id, instanceModalHitId(InstanceModalAction.delete));
      expect(items.last.danger, isTrue);
    });

    test('shows the keys that work on the dashboard', () {
      final List<PopupItem> items = _server();
      expect(_item(items, 'Stop').key, 'S');
      expect(_item(items, 'Restart').key, 'R');
      expect(_item(items, 'Console').key, 'O');
      expect(_item(items, 'Details').key, 'd');
      expect(_item(items, 'Force stop').key, 'X');
      expect(_item(items, 'Delete').key, 'Del');
      expect(_item(_server(state: RuntimeState.stopped), 'Start').key, 's');
    });

    test('no key names two rows', () {
      for (final bool remote in <bool>[false, true]) {
        for (final RuntimeState state in RuntimeState.values) {
          final List<String> keys = <String>[
            for (final PopupItem item in _all(
              _server(state: state, remote: remote),
            ))
              if (item.key.isNotEmpty) item.key,
          ];
          expect(keys.toSet(), hasLength(keys.length), reason: '$keys');
        }
      }
    });

    test('a row that cannot run says why', () {
      String why(List<PopupItem> items, String label) {
        final PopupItem item = _item(items, label);
        expect(item.enabled, isFalse, reason: label);
        return item.value;
      }

      expect(why(_server(state: RuntimeState.stopped), 'Restart'), 'stopped');
      expect(why(_server(), 'Update'), 'running');
      expect(why(_server(locked: true), 'Delete'), 'locked');
      expect(why(_server(remote: true, blocked: true), 'Stop'), 'blocked');
    });

    test('checking and copying the name are always there', () {
      expect(_item(_server(), 'Check').id, checkHitId);
      expect(_item(_server(checked: true), 'Uncheck').id, checkHitId);
      expect(_item(_server(), 'Copy name').id, copyNamesHitId);
    });
  });

  test('the menu for checked servers counts who can take each action', () {
    final List<PopupItem> items = bulkMenuItems(
      remote: false,
      count: (InstanceBulkAction action) =>
          action == InstanceBulkAction.start ? 2 : 0,
      running: false,
    );
    expect(_item(items, 'Start').value, '2');
    expect(_item(items, 'Start').enabled, isTrue);
    expect(_item(items, 'Stop').enabled, isFalse);
    expect(_item(items, 'Send a command').enabled, isFalse);
    expect(_item(items, 'Copy names').id, copyNamesHitId);
    expect(_item(items, 'Clear checks').id, clearSelectionHitId);
    expect(
      _all(items).map((PopupItem item) => item.label),
      isNot(contains('Reinstall')),
    );
  });

  test('the console menu marks its tab and toggles', () {
    final ConsoleView view = ConsoleView(
      console: ConsoleLog.live()..append(<String>['one', 'two']),
    );
    final List<PopupItem> items = consoleMenuItems(
      view: view,
      wrap: true,
      zoomed: false,
      attach: true,
    );
    expect(_item(items, 'Console').checked, isTrue);
    expect(_item(items, 'Errors').checked, isFalse);
    expect(_item(items, 'Wrap lines').checked, isTrue);
    expect(_item(items, 'Full size').checked, isFalse);
    expect(_item(items, 'Newest line').enabled, isFalse);
    expect(_item(items, 'Errors').id, '${consoleTabHitPrefix}errors');
  });

  test('the sort menu marks the order in force', () {
    final MonitorListView list = MonitorListView()
      ..sort = MonitorSort.cpu
      ..reversed = true;
    final List<PopupItem> items = sortMenuItems(list);
    expect(items.where((PopupItem item) => item.checked == true), hasLength(2));
    expect(_item(items, 'CPU').checked, isTrue);
    expect(_item(items, 'Reverse').checked, isTrue);
    expect(_item(items, 'Type').id, '${sortHitPrefix}platform');
  });

  test('ranges and scenes are one choice each', () {
    final List<PopupItem> ranges = rangeMenuItems(monitorRanges[1]);
    expect(ranges, hasLength(monitorRanges.length));
    expect(_item(ranges, '1h').checked, isTrue);
    expect(_item(ranges, '7d').id, '${rangeHitPrefix}10080');
    final SpaceBackground space = SpaceBackground()..scene = SpaceScene.orbit;
    final List<PopupItem> scenes = spaceMenuItems(space);
    expect(
      scenes
          .takeWhile((PopupItem item) => !item.separator)
          .where((PopupItem item) => item.checked == true)
          .single
          .label,
      'Orbit',
    );
  });

  test('the Space menu switches the backdrop and the motion', () {
    final SpaceBackground space = SpaceBackground();
    expect(_item(spaceMenuItems(space), 'Transparent').checked, isFalse);
    expect(_item(spaceMenuItems(space), 'Animated').checked, isTrue);
    for (final String label in <String>['Transparent', 'Animated']) {
      expect(
        pressSpaceMenu(space, _item(spaceMenuItems(space), label).id),
        isTrue,
      );
    }
    expect(pressSpaceMenu(space, consoleWrapHitId), isFalse);
    expect(_item(spaceMenuItems(space), 'Transparent').checked, isTrue);
    expect(_item(spaceMenuItems(space), 'Animated').checked, isFalse);
    space.scene = SpaceScene.off;
    expect(_item(spaceMenuItems(space), 'Transparent').enabled, isTrue);
    expect(_item(spaceMenuItems(space), 'Animated').enabled, isFalse);
  });

  test('the view menu carries the current settings', () {
    final MonitorLayout layout = MonitorLayout()..listHidden = true;
    final List<PopupItem> items = viewMenuItems(
      layout: layout,
      list: layout.list(MonitorView.local),
      servers: true,
      zoomed: false,
      scenes: true,
    );
    PopupItem parent(String label) =>
        items.firstWhere((PopupItem item) => item.label == label);
    expect(parent('Chart range').value, '15m');
    expect(parent('Sort').value, 'Type');
    expect(parent('Space').value, 'Galaxy');
    expect(parent('Server list').checked, isFalse);
    expect(parent('Server list').key, 'h');
    expect(
      viewMenuItems(
        layout: layout,
        list: layout.list(MonitorView.local),
        servers: false,
        zoomed: false,
        scenes: false,
      ).map((PopupItem item) => item.label),
      isNot(contains('Space')),
    );
  });

  test('the workspace menu keeps the danger last and its keys apart', () {
    for (final bool remote in <bool>[false, true]) {
      final List<PopupItem> items = workspaceMenuItems(
        remote: remote,
        networks: true,
        software: !remote,
        consoles: !remote,
        update: true,
      );
      final List<String> keys = <String>[
        for (final PopupItem item in _all(items))
          if (item.key.isNotEmpty) item.key,
      ];
      expect(keys.toSet(), hasLength(keys.length), reason: '$keys');
      expect(
        _all(items).map((PopupItem item) => item.label),
        isNot(contains('Projects')),
      );
      if (!remote) {
        expect(items.last.id, workspaceModalHitId(WorkspaceModalAction.wipe));
        expect(_item(items, 'Server software').id, serverVersionsHitId);
        expect(_item(items, 'All consoles').key, 'g');
      }
    }
  });
}
