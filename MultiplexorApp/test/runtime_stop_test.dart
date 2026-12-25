import 'dart:async';

import 'package:multiplexor/services/runtime_stop.dart';
import 'package:test/test.dart';

void main() {
  test('runtime shutdown grace period is five seconds', () {
    expect(runtimeStopTimeout, const Duration(seconds: 5));
  });

  test('local stops wait a minute, or ten minutes without forcing', () {
    expect(localRuntimeStopTimeout, const Duration(seconds: 60));
    expect(localRuntimeGracefulStopTimeout, const Duration(minutes: 10));
    expect(localRuntimeStopNotice, const Duration(seconds: 5));
    expect(runtimeStopRequestInterval, const Duration(seconds: 5));
  });

  test('clean shutdown returns without forcing', () async {
    final List<String> calls = <String>[];
    final bool graceful = await stopRuntime(
      requestStop: () async => calls.add('stop'),
      isStopped: () async {
        calls.add('check');
        return true;
      },
      forceStop: () async => calls.add('force'),
    );

    expect(graceful, isTrue);
    expect(calls, <String>['stop', 'check']);
  });

  test('unresponsive runtime is forced once after the deadline', () async {
    final Stopwatch elapsed = Stopwatch()..start();
    int forceCount = 0;
    final bool graceful = await stopRuntime(
      requestStop: () async {},
      isStopped: () async => false,
      forceStop: () async => forceCount++,
      timeout: const Duration(milliseconds: 30),
      pollInterval: const Duration(milliseconds: 5),
    );

    expect(graceful, isFalse);
    expect(forceCount, 1);
    expect(elapsed.elapsedMilliseconds, greaterThanOrEqualTo(30));
  });

  test('a server that drops the first request is asked again', () async {
    int requests = 0;
    final bool graceful = await stopRuntime(
      requestStop: () async => requests++,
      isStopped: () async => requests >= 2,
      forceStop: () async => fail('the second request was enough'),
      timeout: const Duration(seconds: 5),
      requestInterval: const Duration(milliseconds: 20),
      pollInterval: const Duration(milliseconds: 5),
    );

    expect(graceful, isTrue);
    expect(requests, 2);
  });

  test(
    'a repeated request that finds the console closed keeps waiting',
    () async {
      int requests = 0;
      int checks = 0;
      final bool graceful = await stopRuntime(
        requestStop: () async {
          if (++requests > 1) throw TimeoutException('console closed');
        },
        isStopped: () async => requests >= 2 && ++checks >= 3,
        forceStop: () async => fail('the server was still saving'),
        timeout: const Duration(seconds: 5),
        requestInterval: const Duration(milliseconds: 5),
        pollInterval: const Duration(milliseconds: 5),
      );

      expect(graceful, isTrue);
    },
  );

  test('stalled graceful request cannot prevent force stop', () async {
    bool forced = false;
    final bool graceful = await stopRuntime(
      requestStop: () => Completer<void>().future,
      isStopped: () async => false,
      forceStop: () async => forced = true,
      timeout: const Duration(milliseconds: 20),
    );

    expect(graceful, isFalse);
    expect(forced, isTrue);
  });

  test('stalled runtime check cannot prevent force stop', () async {
    bool forced = false;
    final bool graceful = await stopRuntime(
      requestStop: () async {},
      isStopped: () => Completer<bool>().future,
      forceStop: () async => forced = true,
      timeout: const Duration(milliseconds: 20),
    );

    expect(graceful, isFalse);
    expect(forced, isTrue);
  });

  test('rejected shutdown is reported without bypassing the rejection', () {
    return expectLater(
      stopRuntime(
        requestStop: () async => throw StateError('permission denied'),
        isStopped: () async => false,
        forceStop: () async => fail('must not force a rejected operation'),
      ),
      throwsStateError,
    );
  });

  test('a forced stop asks with SIGTERM before it kills', () async {
    final List<String> calls = <String>[];
    bool alive = true;
    final bool saved = await terminateBeforeKill(
      terminate: () {
        calls.add('term');
        alive = false;
      },
      exited: () async => !alive,
      kill: () async => calls.add('kill'),
      pollInterval: const Duration(milliseconds: 5),
    );

    expect(saved, isTrue);
    expect(calls, <String>['term']);
  });

  test('a server ignoring SIGTERM is killed after the grace period', () async {
    final List<String> calls = <String>[];
    final Stopwatch elapsed = Stopwatch()..start();
    final bool saved = await terminateBeforeKill(
      terminate: () => calls.add('term'),
      exited: () async => false,
      kill: () async => calls.add('kill'),
      grace: const Duration(milliseconds: 30),
      pollInterval: const Duration(milliseconds: 5),
    );

    expect(saved, isFalse);
    expect(calls, <String>['term', 'kill']);
    expect(elapsed.elapsedMilliseconds, greaterThanOrEqualTo(30));
  });

  test('servers get fifteen seconds to save after SIGTERM', () {
    expect(localRuntimeTermGrace, const Duration(seconds: 15));
  });
}
