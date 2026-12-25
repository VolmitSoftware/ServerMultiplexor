import 'dart:async';

import 'package:multiplexor/services/monitor/monitor_operations.dart';
import 'package:multiplexor/services/monitor/monitor_modal.dart';
import 'package:test/test.dart';

void main() {
  test(
    'power buttons and keys stay inline while interactive actions prompt',
    () {
      for (final remote in [true, false]) {
        expect(
          MonitorCommand.forButton(InstanceModalAction.stop, remote: remote),
          MonitorCommand.stop,
        );
        expect(
          MonitorCommand.forButton(InstanceModalAction.start, remote: remote),
          MonitorCommand.start,
        );
        expect(
          MonitorCommand.forButton(InstanceModalAction.restart, remote: remote),
          MonitorCommand.restart,
        );
        for (final action in [
          InstanceModalAction.delete,
          InstanceModalAction.console,
          InstanceModalAction.settings,
        ]) {
          expect(MonitorCommand.forButton(action, remote: remote), isNull);
        }
      }
      expect(
        MonitorCommand.forButton(InstanceModalAction.folder, remote: true),
        isNull,
      );
      expect(
        MonitorCommand.forButton(InstanceModalAction.folder, remote: false),
        MonitorCommand.folder,
      );
    },
  );
  test(
    'overlapping actions cannot redirect a stop or duplicate its targets',
    () async {
      final operations = MonitorOperations();
      final first = Completer<String>();
      final second = Completer<String>();
      final completed = <String>[];
      final delivered = Completer<void>();
      operations.onComplete = (labels) {
        completed.addAll(labels.keys);
        delivered.complete();
      };
      expect(
        operations.start({'plugin/a': 'STOPPING'}, () => first.future),
        isTrue,
      );
      expect(operations.pending['plugin/a'], 'STOPPING');
      expect(
        operations.start({
          'plugin/a': 'STOPPING',
          'forge/a': 'STOPPING',
        }, () => throw 'duplicate'),
        isFalse,
      );
      expect(
        operations.start({'forge/a': 'STARTING'}, () => second.future),
        isTrue,
      );
      second.complete('Started forge/a');
      await delivered.future;
      expect(operations.pending, {'plugin/a': 'STOPPING'});
      expect(completed, ['forge/a']);
      operations.onComplete = null;
      first.complete('Stopped plugin/a');
      await operations.settle();
      expect(operations.busy, isFalse);
      expect(operations.pending, isEmpty);
      expect(completed, ['forge/a']);
      expect(operations.takeNotice(), 'Stopped plugin/a');
      expect(operations.takeNotice(), isNull);
    },
  );
  test(
    'rechecked batch releases skipped rows without clearing later commands',
    () async {
      final operations = MonitorOperations();
      final narrowed = Completer<void>();
      final finish = Completer<String>();
      final batchDone = Completer<void>();
      final other = Completer<String>();
      operations.onComplete = (labels) {
        if (labels.containsKey('a')) batchDone.complete();
      };
      operations.startBatch({'a': 'CHECKING', 'b': 'STOPPING'}, (narrow) {
        narrow({'a': 'STOPPING'});
        narrowed.complete();
        return finish.future;
      });
      await narrowed.future;
      expect(operations.pending, {'a': 'STOPPING'});
      expect(operations.start({'b': 'STARTING'}, () => other.future), isTrue);
      finish.complete('Stopped a');
      await batchDone.future;
      expect(operations.pending, {'b': 'STARTING'});
      other.complete('Started b');
      await operations.settle();
    },
  );

  test('only work that can end early is stopped', () async {
    final MonitorOperations operations = MonitorOperations();
    final Completer<String> copy = Completer<String>();
    operations
      ..startBatch(
        <String, String>{'a': 'COPYING'},
        (_) => copy.future,
        stop: () => copy.complete('Stopped'),
      )
      ..start(<String, String>{'b': 'STARTING'}, () async => 'Started');
    expect(operations.canStop('a'), isTrue);
    expect(operations.canStop('b'), isFalse);
    operations
      ..stop('b')
      ..stop('a');
    await operations.settle();
    expect(operations.canStop('a'), isFalse);
    expect(operations.pending, isEmpty);
  });

  test('failed work unlocks the row and reports one safe line', () async {
    final operations = MonitorOperations();
    operations.start({
      'a': 'STOPPING',
    }, () => throw StateError('\x1b[31mDenied\naccess\x1b[0m'));
    await operations.settle();
    expect(operations.contains('a'), isFalse);
    expect(operations.takeNotice(), 'Failed · Denied access');
  });
}
