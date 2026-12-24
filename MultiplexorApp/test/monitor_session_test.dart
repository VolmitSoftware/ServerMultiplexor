import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/monitor/monitor_activity.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/monitor/monitor_keymap.dart';
import 'package:multiplexor/services/monitor/monitor_layout.dart';
import 'package:multiplexor/services/monitor/monitor_list_view.dart';
import 'package:multiplexor/services/monitor/monitor_space.dart';
import 'package:multiplexor/services/runtime_state.dart';
import 'package:multiplexor/utils/terminal/space.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

import 'support/monitor_fleet.dart';

void main() {
  group('The dashboard arrangement', () {
    late Directory directory;
    late File file;
    setUp(() {
      directory = Directory.systemTemp.createTempSync('mx-layout-');
      file = File('${directory.path}/state/dashboard.json');
    });
    tearDown(() => directory.deleteSync(recursive: true));

    test('comes back in the next session', () {
      final MonitorLayout layout = MonitorLayout(file: file)
        ..toggleList()
        ..wrap = false
        ..range = monitorRanges.last;
      layout.space
        ..scene = SpaceScene.orbit
        ..transparent = true
        ..animated = false;
      layout.list(MonitorView.local)
        ..sort = MonitorSort.cpu
        ..reversed = true;
      layout.save();

      final MonitorLayout next = MonitorLayout(file: file);
      expect(next.listHidden, isTrue);
      expect(next.wrap, isFalse);
      expect(next.range, monitorRanges.last);
      expect(next.space.scene, SpaceScene.orbit);
      expect(next.space.transparent, isTrue);
      expect(next.space.animated, isFalse);
      expect(next.list(MonitorView.local).sort, MonitorSort.cpu);
      expect(next.list(MonitorView.local).reversed, isTrue);
      expect(next.list(MonitorView.remote).sort, MonitorSort.platform);
    });

    test('is written only when something changed', () {
      final MonitorLayout layout = MonitorLayout(file: file)..save();
      file.deleteSync();
      layout.save();
      expect(file.existsSync(), isFalse);
      layout
        ..toggleList()
        ..save();
      expect(file.existsSync(), isTrue);
    });

    test('a damaged or outdated file gives the defaults', () {
      file.parent.createSync(recursive: true);
      for (final String text in <String>[
        '{',
        '[]',
        jsonEncode(<String, Object?>{
          'scene': 'nebula',
          'range_minutes': 'long',
          'sort_local': '-weight',
        }),
      ]) {
        file.writeAsStringSync(text);
        final MonitorLayout layout = MonitorLayout(file: file);
        expect(layout.space.scene, SpaceScene.galaxy);
        expect(layout.space.transparent, isFalse);
        expect(layout.space.animated, isTrue);
        expect(layout.range, monitorRanges.first);
        expect(layout.list(MonitorView.local).sort, MonitorSort.platform);
      }
    });
  });

  test('activity lists the newest first and keeps the last 200', () {
    final MonitorActivity activity = MonitorActivity()
      ..add('  ')
      ..add('Started lobby', time: DateTime(2026, 12, 23, 9, 5))
      ..add('Start failed', failed: true, time: DateTime(2026, 12, 23, 20, 14));
    expect(activity.lines, <({String text, bool failed})>[
      (text: '20:14  Start failed', failed: true),
      (text: '09:05  Started lobby', failed: false),
    ]);
    for (int event = 0; event < 250; event++) {
      activity.add('Event $event');
    }
    expect(activity.lines, hasLength(200));
    expect(activity.lines.first.text, endsWith('Event 249'));
  });

  test('servers become bodies by state, load, memory and focus', () {
    final MonitorTheme theme = MonitorTheme.detect(
      env: <String, String>{'COLORTERM': 'truecolor'},
      isTty: true,
    );
    final List<SpaceBody> bodies = spaceBodies(
      fleet(pending: const <String, String>{'skyblock': 'starting'}),
      theme,
      focused: 'survival',
    );
    SpaceBody body(String name) =>
        bodies.firstWhere((SpaceBody body) => body.name == name);

    expect(bodies, hasLength(5));
    expect(body('survival').load, closeTo(0.8, 0.001));
    expect(body('survival').focused, isTrue);
    expect(body('lobby').focused, isFalse);
    expect(body('creative').live, isTrue);
    expect(body('skyblock').live, isFalse);
    expect(body('skyblock').pending, isTrue);
    expect(body('skyblock').load, 0);
    expect(body('modded').tone, isNot(body('lobby').tone));
  });

  test('only a change between two readings sends a signal', () {
    expect(
      spaceSignals(
        const <String, RuntimeState>{
          'a': RuntimeState.stopped,
          'b': RuntimeState.running,
          'c': RuntimeState.stopped,
          'd': RuntimeState.running,
        },
        const <String, RuntimeState>{
          'a': RuntimeState.running,
          'b': RuntimeState.stopped,
          'c': RuntimeState.starting,
          'd': RuntimeState.running,
          'new': RuntimeState.running,
        },
      ),
      <SpaceSignal>[SpaceSignal.started, SpaceSignal.stopped],
    );
  });
}
