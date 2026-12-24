import 'dart:async';

import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/monitor_cadence.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/monitor/monitor_selection.dart';
import 'package:test/test.dart';

MonitorSnapshot _remote(List<String> instances, {bool connected = true}) =>
    MonitorSnapshot(
      instances: instances,
      history: const <String, List<MetricSample>>{},
      consumerName: connected ? 'remote:prod' : 'remote:not connected',
      view: MonitorView.remote,
    );

void main() {
  group('applyMonitorReload', () {
    test('follows the focused server to its new position', () {
      final MonitorReload reload = applyMonitorReload(
        next: _remote(<String>['c', 'a', 'b']),
        fleet: const <String>['c', 'a', 'b'],
        focusBasis: const <String>['a', 'b', 'c'],
        selectedIndex: 1,
      );
      expect(reload.selectedIndex, 2);
      expect(reload.focusBasis, <String>['c', 'a', 'b']);
    });

    test('keeps focus through a failed capture and restores it after', () {
      final MonitorReload outage = applyMonitorReload(
        next: _remote(const <String>[], connected: false),
        fleet: const <String>[],
        focusBasis: const <String>['a', 'b', 'c'],
        selectedIndex: 2,
      );
      expect(outage.selectedIndex, 2);
      expect(outage.focusBasis, <String>['a', 'b', 'c']);

      final MonitorReload back = applyMonitorReload(
        next: _remote(<String>['a', 'b', 'c']),
        fleet: const <String>['a', 'b', 'c'],
        focusBasis: outage.focusBasis,
        selectedIndex: outage.selectedIndex,
      );
      expect(back.selectedIndex, 2);
    });

    test('closes the detail view and card of a deleted server', () {
      final MonitorReload reload = applyMonitorReload(
        next: _remote(<String>['a']),
        fleet: const <String>['a'],
        focusBasis: const <String>['a', 'b'],
        selectedIndex: 1,
        detailInstance: 'b',
        modalInstance: 'b',
      );
      expect(reload.closeDetail, isTrue);
      expect(reload.closeModal, isTrue);
      expect(reload.selectedIndex, 0);
    });

    test('leaves views on a server that still exists open', () {
      final MonitorReload reload = applyMonitorReload(
        next: _remote(<String>['a', 'b']),
        fleet: const <String>['a', 'b'],
        focusBasis: const <String>['a', 'b'],
        selectedIndex: 1,
        detailInstance: 'b',
        modalInstance: 'a',
      );
      expect(reload.closeDetail, isFalse);
      expect(reload.closeModal, isFalse);
    });

    test('a failed capture closes nothing', () {
      final MonitorReload reload = applyMonitorReload(
        next: _remote(const <String>[], connected: false),
        fleet: const <String>[],
        focusBasis: const <String>['a'],
        selectedIndex: 0,
        detailInstance: 'a',
        modalInstance: 'a',
      );
      expect(reload.closeDetail, isFalse);
      expect(reload.closeModal, isFalse);
    });
  });

  group('MonitorRefresher', () {
    test('a requested refresh during a sweep runs once it finishes', () async {
      final List<Completer<void>> runs = <Completer<void>>[];
      final MonitorRefresher refresher = MonitorRefresher(() {
        final Completer<void> run = Completer<void>();
        runs.add(run);
        return run.future;
      });

      refresher.kick();
      refresher.kick(queue: true);
      refresher.kick(queue: true);
      expect(runs, hasLength(1));

      runs.first.complete();
      await pumpEventQueue();
      expect(runs, hasLength(2), reason: 'the queued kick is served once');

      runs.last.complete();
      await pumpEventQueue();
      expect(runs, hasLength(2));
      expect(refresher.running, isFalse);
    });

    test('a cadence kick during a sweep is dropped', () async {
      final List<Completer<void>> runs = <Completer<void>>[];
      final MonitorRefresher refresher = MonitorRefresher(() {
        final Completer<void> run = Completer<void>();
        runs.add(run);
        return run.future;
      });

      refresher.kick();
      refresher.kick();
      runs.first.complete();
      await pumpEventQueue();

      expect(runs, hasLength(1));
      expect(refresher.running, isFalse);
    });

    test('whenIdle waits out a running refresh and its queued rerun', () async {
      final List<Completer<void>> runs = <Completer<void>>[];
      final MonitorRefresher refresher = MonitorRefresher(() {
        final Completer<void> run = Completer<void>();
        runs.add(run);
        return run.future;
      });
      await refresher.whenIdle(const Duration(seconds: 5));

      refresher.kick();
      refresher.kick(queue: true);
      bool idle = false;
      unawaited(
        refresher.whenIdle(const Duration(seconds: 5)).then((_) => idle = true),
      );

      runs.first.complete();
      await pumpEventQueue();
      expect(idle, isFalse, reason: 'the queued rerun is still running');

      runs.last.complete();
      await pumpEventQueue();
      expect(idle, isTrue);
    });

    test('whenIdle gives up on a refresh that never finishes', () async {
      final MonitorRefresher refresher = MonitorRefresher(
        () => Completer<void>().future,
      );
      refresher.kick();

      await refresher.whenIdle(const Duration(milliseconds: 20));
      expect(refresher.running, isTrue);
    });

    test('a failed refresh does not stop the next one', () async {
      int calls = 0;
      final MonitorRefresher refresher = MonitorRefresher(() async {
        calls++;
        throw StateError('capture failed');
      });

      refresher.kick();
      await pumpEventQueue();
      refresher.kick();
      await pumpEventQueue();

      expect(calls, 2);
    });
  });

  group('MonitorRedrawGate', () {
    final DateTime start = DateTime.utc(2026, 11, 11, 12, 0, 10);
    const Object key = 'clock 12:00';

    MonitorRedrawGate builtGate() =>
        MonitorRedrawGate()..built(now: start, key: key);

    test('builds the first frame', () {
      expect(MonitorRedrawGate().due(now: start, key: key), isTrue);
    });

    test('stays clean until something changes', () {
      expect(
        builtGate().due(
          now: start.add(const Duration(milliseconds: 1500)),
          key: key,
        ),
        isFalse,
      );
    });

    test('a marked change rebuilds', () {
      final MonitorRedrawGate gate = builtGate()..markDirty();
      expect(gate.due(now: start, key: key), isTrue);
    });

    test('a changed time key rebuilds', () {
      expect(builtGate().due(now: start, key: 'clock 12:01'), isTrue);
    });

    test('rebuilds every two seconds regardless', () {
      expect(
        builtGate().due(now: start.add(const Duration(seconds: 2)), key: key),
        isTrue,
      );
    });
  });
}
