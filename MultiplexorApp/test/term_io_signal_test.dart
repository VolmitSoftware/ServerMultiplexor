@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test(
    'hangup and terminate run exit hooks before the process exits',
    () async {
      final Directory dir = Directory.systemTemp.createTempSync('mx-signal-');
      addTearDown(() => dir.deleteSync(recursive: true));
      for (final (ProcessSignal signal, int code) in <(ProcessSignal, int)>[
        (ProcessSignal.sigterm, 143),
        (ProcessSignal.sighup, 129),
      ]) {
        final File ran = File(p.join(dir.path, '${signal.name}.ran'));
        final Process child = await Process.start(
          Platform.resolvedExecutable,
          <String>['run', 'test/support/signal_exit_hook.dart', ran.path],
        );
        final Completer<void> ready = Completer<void>();
        child.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((String line) {
              if (line == 'ready' && !ready.isCompleted) ready.complete();
            });
        unawaited(child.stderr.drain<void>());
        await ready.future.timeout(const Duration(seconds: 60));

        child.kill(signal);
        expect(
          await child.exitCode.timeout(const Duration(seconds: 10)),
          code,
          reason: signal.name,
        );
        expect(ran.readAsStringSync(), 'released', reason: signal.name);
      }
    },
    timeout: const Timeout(Duration(seconds: 150)),
  );
}
