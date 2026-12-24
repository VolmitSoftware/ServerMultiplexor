@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/real_tmux.dart';

void main() {
  test('a prompt ends with its terminal instead of reading forever', () async {
    final Directory dir = Directory.systemTemp.createTempSync('mx-hangup-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final RealTmux? tmux = await RealTmux.start(dir);
    if (tmux == null) {
      markTestSkipped('tmux is unavailable');
      return;
    }
    addTearDown(tmux.kill);
    final File started = File(p.join(dir.path, 'pid'));
    await tmux.newSession(
      'prompt',
      "'${Platform.resolvedExecutable}' run "
          "test/support/waiting_prompt.dart '${started.path}'",
    );
    Future<bool> until(FutureOr<bool> Function() met, int seconds) async {
      final Stopwatch waited = Stopwatch()..start();
      while (waited.elapsed.inSeconds < seconds) {
        if (await met()) return true;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      return false;
    }

    expect(
      await until(() => started.existsSync() && started.lengthSync() > 0, 120),
      isTrue,
      reason: 'the prompt never started',
    );
    final String child = started.readAsStringSync();
    addTearDown(() => Process.run('kill', <String>['-9', child]));
    expect(
      await until(
        () async => (await tmux.tmux(<String>[
          'capture-pane',
          '-p',
          '-t',
          'prompt',
        ])).stdout.toString().contains('Continue'),
        20,
      ),
      isTrue,
      reason: 'the prompt never appeared',
    );

    await tmux.tmux(<String>['kill-server']);
    expect(
      await until(
        () async =>
            (await Process.run('kill', <String>['-0', child])).exitCode != 0,
        20,
      ),
      isTrue,
      reason: 'still running without a terminal',
    );
  }, timeout: const Timeout(Duration(seconds: 200)));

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
