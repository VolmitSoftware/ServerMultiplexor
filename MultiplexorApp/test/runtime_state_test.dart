import 'dart:io';

import 'package:multiplexor/services/runtime_state.dart';
import 'package:test/test.dart';

void main() {
  test('recovers missing console output only from the current run', () {
    final dir = Directory.systemTemp.createTempSync('multiplexor-log-state-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final console = File('${dir.path}/console.log')
      ..writeAsStringSync('Starting');
    final latest = File('${dir.path}/latest.log');
    final launch = DateTime.utc(2026, 12, 16);
    latest.writeAsStringSync('[Server thread/INFO]: Done (16.978s)!\n');
    latest.setLastModifiedSync(launch.add(const Duration(minutes: 1)));
    expect(readRuntimeLogState(console, latest), RuntimeState.starting);
    console.writeAsStringSync(
      '2026-12-16T00:00:06.920679Z ServerMain ERROR Unable to locate appender "MinimalConsole" for logger config "root"\r\n',
    );
    expect(readRuntimeLogState(console, latest), RuntimeState.running);
    latest.setLastModifiedSync(launch);
    expect(readRuntimeLogState(console, latest), RuntimeState.starting);
    latest.writeAsStringSync('Stopping server', mode: FileMode.append);
    latest.setLastModifiedSync(launch.add(const Duration(minutes: 2)));
    expect(readRuntimeLogState(console, latest), RuntimeState.stopping);
    latest.deleteSync();
    expect(readRuntimeLogState(console, latest), RuntimeState.starting);
  });

  group('classifyRuntimeLogTail', () {
    test('returns starting when no markers are present', () {
      const String log = '''
[12:00:01 INFO]: Environment: Environment[sessionHost=https://...]
[12:00:02 INFO]: Loaded 1290 recipes
[12:00:03 INFO]: Preparing level "world"
''';
      expect(classifyRuntimeLogTail(log), RuntimeState.starting);
    });

    test('returns starting for an empty log', () {
      expect(classifyRuntimeLogTail(''), RuntimeState.starting);
    });

    test('returns running when Done marker is the latest marker', () {
      const String log = '''
[12:00:03 INFO]: Preparing level "world"
[12:00:09 INFO]: Done (6.221s)! For help, type "help"
[12:01:00 INFO]: Player joined the game
''';
      expect(classifyRuntimeLogTail(log), RuntimeState.running);
    });

    test('matches vanilla-style thread-prefixed Done marker', () {
      const String log =
          '[Server thread/INFO]: Done (8.110s)! For help, type "help"';
      expect(classifyRuntimeLogTail(log), RuntimeState.running);
    });

    test('returns stopping when Stopping server follows Done', () {
      const String log = '''
[12:00:09 INFO]: Done (6.221s)! For help, type "help"
[12:30:00 INFO]: Stopping server
''';
      expect(classifyRuntimeLogTail(log), RuntimeState.stopping);
    });

    test('returns stopping when restart shutdown follows Done', () {
      const String log = '''
[12:00:09 INFO]: Done (6.221s)! For help, type "help"
[12:30:00 INFO]: Attempting to restart with ./multiplexor-restart.sh
''';
      expect(classifyRuntimeLogTail(log), RuntimeState.stopping);
    });

    test('returns running again after a restart completes in same tail', () {
      const String log = '''
[12:30:00 INFO]: Stopping server
[12:31:09 INFO]: Done (5.004s)! For help, type "help"
''';
      expect(classifyRuntimeLogTail(log), RuntimeState.running);
    });

    test('does not treat chat text containing done as the ready marker', () {
      const String log = '[12:00:05 INFO]: <player> are we done (yet)?';
      expect(classifyRuntimeLogTail(log), RuntimeState.starting);
    });

    test('matches a Done marker with no log-line prefix', () {
      // Some console-log formats strip the "[time INFO]: " prefix, so the
      // ready line arrives as a bare "Done (Xs)!". This is the format that
      // left long-running servers stuck on "starting"/"restarting".
      const String log = 'Done (10.004s)! For help, type "help"';
      expect(classifyRuntimeLogTail(log), RuntimeState.running);
    });

    test('does not treat "Done preparing level" as the ready marker', () {
      const String log = 'Done preparing level "world" (0.473s)';
      expect(classifyRuntimeLogTail(log), RuntimeState.starting);
    });
  });

  group('logContainsReadyMarker', () {
    test('detects the ready marker with and without a prefix', () {
      expect(logContainsReadyMarker('Done (10.004s)! For help'), isTrue);
      expect(
        logContainsReadyMarker('[Server thread/INFO]: Done (8.1s)!'),
        isTrue,
      );
    });

    test('rejects chat and intermediate lines', () {
      expect(logContainsReadyMarker('<player> are we done (yet)?'), isFalse);
      expect(logContainsReadyMarker('Done preparing level "world"'), isFalse);
      expect(logContainsReadyMarker(''), isFalse);
    });
  });

  group('runtimeRestartMarkerFresh', () {
    final DateTime now = DateTime(2026, 6, 9, 12, 0, 0);

    test('returns true when marker is recent', () {
      expect(
        runtimeRestartMarkerFresh(
          now.subtract(const Duration(seconds: 30)),
          now,
        ),
        isTrue,
      );
    });

    test('returns true at exactly the ttl boundary', () {
      expect(
        runtimeRestartMarkerFresh(now.subtract(runtimeRestartMarkerTtl), now),
        isTrue,
      );
    });

    test('returns false when marker is older than the ttl', () {
      expect(
        runtimeRestartMarkerFresh(
          now.subtract(runtimeRestartMarkerTtl + const Duration(seconds: 1)),
          now,
        ),
        isFalse,
      );
    });

    test('tolerates small clock skew into the future', () {
      expect(
        runtimeRestartMarkerFresh(now.add(const Duration(seconds: 5)), now),
        isTrue,
      );
    });

    test('rejects large clock skew into the future', () {
      expect(
        runtimeRestartMarkerFresh(now.add(const Duration(minutes: 5)), now),
        isFalse,
      );
    });
  });
}
