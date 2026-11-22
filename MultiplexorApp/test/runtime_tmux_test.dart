import 'dart:async';
import 'dart:io';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/native_command_service.dart';
import 'package:multiplexor/utils/process_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/real_tmux.dart';

/// Runtime lifecycle against a real, private tmux server. Base indexes are
/// set to 1 so any hard-coded `:0` / `:0.0` target fails visibly.
void main() {
  late Directory root;
  late ManagerContext context;
  late ConsumerService consumers;
  late String consumerRoot;
  late String runtimeDir;
  RealTmux? tmux;
  late NativeCommandService service;
  final List<Process> foreign = <Process>[];

  setUp(() async {
    root = Directory.systemTemp.createTempSync('multiplexor-tmux-');
    context = ManagerContext(rootDir: root.path, verbose: false);
    consumers = ConsumerService(context);
    consumerRoot = consumers.rootFor(ConsumerProfile.plugin);
    runtimeDir = p.join(consumerRoot, 'state', 'runtime');
    tmux = await RealTmux.start(
      root,
      config: 'set -g base-index 1\nset -g pane-base-index 1\n',
    );
    service = NativeCommandService(
      context: context,
      consumerService: consumers,
      javaInspector: (String _) async => 25,
      processExecutor: tmux?.run,
    );
  });

  tearDown(() async {
    for (final Process process in foreign) {
      process.kill(ProcessSignal.sigkill);
    }
    foreign.clear();
    await tmux?.kill();
    service.disposeRcon();
    root.deleteSync(recursive: true);
  });

  Future<CapturedResult> run(List<String> args) =>
      service.execute(args, stream: false);

  Future<void> create(String name) async {
    final CapturedResult result = await run(<String>[
      'instance',
      'create',
      name,
      '--isolated',
    ]);
    expect(result.exitCode, 0, reason: result.stderr);
    File(
      p.join(consumerRoot, 'instances', name, 'server.jar'),
    ).writeAsStringSync('placeholder; the fake java never reads it');
  }

  Future<void> useFakeJava(String name, {int stopDelaySeconds = 0}) async {
    final File java = File(p.join(root.path, 'fake-java-$name'))
      ..writeAsStringSync('''#!/bin/sh
echo '[00:00:00 INFO]: Done (0.1s)! For help, type "help"'
while IFS= read -r line; do
  echo "console: \$line"
  if [ "\$line" = "stop" ]; then
    echo '[00:00:01 INFO]: Stopping server'
    sleep $stopDelaySeconds
    exit 0
  fi
done
''');
    expect(
      (await Process.run('chmod', <String>['755', java.path])).exitCode,
      0,
    );
    final CapturedResult set = await run(<String>[
      'runtime',
      'settings',
      'set-java',
      java.path,
      '--instance',
      name,
    ]);
    expect(set.exitCode, 0, reason: set.stderr);
  }

  Future<String> stateOf(String name) async {
    final CapturedResult states = await run(<String>['runtime', 'states']);
    for (final String line in states.stdout.split('\n')) {
      final List<String> fields = line.split('\t');
      if (fields.first == name) return fields[1];
    }
    fail('no state row for $name');
  }

  Future<void> waitFor(
    Future<bool> Function() condition,
    String describe, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final DateTime deadline = DateTime.now().add(timeout);
    while (!await condition()) {
      if (DateTime.now().isAfter(deadline)) fail('timed out: $describe');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<Process> foreignProcess() async {
    final Process process = await Process.start('sleep', <String>['30']);
    foreign.add(process);
    return process;
  }

  Future<bool> exited(Process process) => process.exitCode
      .then((_) => true)
      .timeout(const Duration(milliseconds: 300), onTimeout: () => false);

  /// A process named java, running in the instance directory, is what the
  /// ownership check accepts. A link, because macOS kills a copied system
  /// binary on launch.
  Future<Process> fakeJvm(String name) async {
    final Link java = Link(p.join(root.path, 'jdk-$name', 'java'))
      ..createSync('/bin/sleep', recursive: true);
    final Process jvm = await Process.start(java.path, <String>[
      '30',
    ], workingDirectory: p.join(consumerRoot, 'instances', name));
    foreign.add(jvm);
    // A dead fake would let every ownership assertion pass vacuously.
    expect(await exited(jvm), isFalse);
    return jvm;
  }

  bool skipWithoutTmux() {
    if (tmux != null) return false;
    markTestSkipped('tmux is unavailable');
    return true;
  }

  test('session targets match instance names exactly', () async {
    if (skipWithoutTmux()) return;
    await create('test');
    await create('test2');
    await tmux!.newSession('mc-plugin-test2', 'sleep 60');

    final CapturedResult status = await run(<String>[
      'runtime',
      'status',
      'test',
    ]);
    expect(status.stdout, contains('[WARN] Runtime stopped: test'));
    expect((await run(<String>['runtime', 'list'])).stdout.trim(), 'test2');

    expect((await run(<String>['runtime', 'stop', 'test'])).exitCode, 0);
    expect(
      (await run(<String>['runtime', 'stop', 'test', '--force'])).exitCode,
      0,
    );
    expect((await run(<String>['instance', 'delete', 'test'])).exitCode, 0);
    expect(await tmux!.hasSession('mc-plugin-test2'), isTrue);
  });

  test('dotted names keep their dashed session name', () async {
    if (skipWithoutTmux()) return;
    await create('a.b');
    await tmux!.newSession('mc-plugin-a-b', 'sleep 60');

    expect(await stateOf('a.b'), isNot('stopped'));
  });

  test(
    'start logs the pane under base-index 1 and stop waits for the save',
    () async {
      if (skipWithoutTmux()) return;
      await create('life');
      await useFakeJava('life', stopDelaySeconds: 6);

      final CapturedResult started = await run(<String>[
        'runtime',
        'start',
        'life',
        '--no-console',
      ]);
      expect(started.exitCode, 0, reason: started.stderr);
      await waitFor(
        () async => await stateOf('life') == 'running',
        'state running from the piped log',
      );

      final File marker = File(p.join(runtimeDir, 'life.restart-pending'))
        ..writeAsStringSync('pending\n');
      final CapturedResult stopped = await run(<String>[
        'runtime',
        'stop',
        'life',
      ]);
      expect(stopped.exitCode, 0, reason: stopped.stderr);
      expect(stopped.stdout, contains('Waiting for life'));
      expect(stopped.stdout, contains('(graceful)'));
      expect(stopped.stdout, isNot(contains('forcing')));
      expect(await tmux!.hasSession('mc-plugin-life'), isFalse);
      expect(marker.existsSync(), isFalse);
      expect(
        File(p.join(runtimeDir, 'life.log')).readAsStringSync(),
        contains('console: stop'),
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  test('graceful stop reports instead of killing a stuck server', () async {
    if (skipWithoutTmux()) return;
    await create('stuck');
    await tmux!.newSession('mc-plugin-stuck', 'sleep 60');
    final NativeCommandService refusing = NativeCommandService(
      context: context,
      consumerService: consumers,
      processExecutor: (String executable, List<String> args) async =>
          executable == 'tmux' && args.first == 'send-keys'
          ? ProcessResult(0, 1, '', 'refused')
          : tmux!.run(executable, args),
    );
    addTearDown(refusing.disposeRcon);

    final CapturedResult stopped = await refusing.execute(<String>[
      'runtime',
      'stop',
      'stuck',
      '--graceful',
    ], stream: false);
    expect(stopped.exitCode, 1);
    expect(stopped.stderr, contains('was not killed'));
    expect(await tmux!.hasSession('mc-plugin-stuck'), isTrue);
    expect(
      (await run(<String>[
        'runtime',
        'stop',
        'stuck',
        '--graceful',
        '--force',
      ])).exitCode,
      2,
    );
  });

  test('console keys are scoped and gone after the console exits', () async {
    if (skipWithoutTmux()) return;
    // Unique so the attach, which uses the default tmux server, finds nothing.
    final String name = 'console-$pid';
    await create(name);
    await tmux!.newSession('mc-plugin-$name', 'sleep 60');
    await tmux!.tmux(<String>[
      'bind-key',
      '-T',
      'root',
      'Right',
      'display-message',
      'mine',
    ]);

    await run(<String>['runtime', 'console', name]);

    final String keys = (await tmux!.tmux(<String>[
      'list-keys',
      '-T',
      'root',
    ])).stdout.toString();
    expect(keys, isNot(contains('@multiplexor')));
    expect(keys, contains('display-message mine'));
    final ProcessResult flag = await tmux!.tmux(<String>[
      'show-options',
      '-v',
      '-t',
      '=mc-plugin-$name:',
      '@multiplexor-console',
    ]);
    expect(flag.stdout.toString().trim(), 'on');
  });

  test('one tmux call serves a whole metrics sweep', () async {
    if (skipWithoutTmux()) return;
    for (final String name in <String>['m1', 'm2', 'm3']) {
      await create(name);
      await tmux!.newSession('mc-plugin-$name', 'sleep 60');
    }
    tmux!.calls.clear();

    final CapturedResult metrics = await run(<String>['runtime', 'metrics']);
    expect(metrics.exitCode, 0, reason: metrics.stderr);
    expect(metrics.stdout.trim().split('\n'), hasLength(3));
    expect(tmux!.calls, hasLength(1));
    expect(tmux!.calls.single.first, 'list-panes');
  });

  test('a pid file without a session is stale and never signalled', () async {
    if (skipWithoutTmux()) return;
    await create('stale');
    final Process sleeper = await foreignProcess();
    final File pidFile = File(p.join(runtimeDir, 'stale.server.pid'))
      ..createSync(recursive: true)
      ..writeAsStringSync('${sleeper.pid}\n')
      ..setLastModifiedSync(
        DateTime.now().subtract(const Duration(minutes: 1)),
      );

    final CapturedResult status = await run(<String>[
      'runtime',
      'status',
      'stale',
    ]);
    expect(status.stdout, contains('[WARN] Runtime stopped: stale'));
    expect(pidFile.existsSync(), isFalse);

    pidFile
      ..writeAsStringSync('${sleeper.pid}\n')
      ..setLastModifiedSync(
        DateTime.now().subtract(const Duration(minutes: 1)),
      );
    expect(
      (await run(<String>['runtime', 'stop', 'stale', '--force'])).exitCode,
      0,
    );
    expect(await exited(sleeper), isFalse);
    expect(pidFile.existsSync(), isFalse);
  });

  test('force stop kills the session but not a foreign pid', () async {
    if (skipWithoutTmux()) return;
    await create('owned');
    await tmux!.newSession('mc-plugin-owned', 'sleep 60');
    final Process sleeper = await foreignProcess();
    File(p.join(runtimeDir, 'owned.server.pid'))
      ..createSync(recursive: true)
      ..writeAsStringSync('${sleeper.pid}\n');

    final CapturedResult stopped = await run(<String>[
      'runtime',
      'stop',
      'owned',
      '--force',
    ]);
    expect(stopped.exitCode, 0, reason: stopped.stderr);
    expect(await tmux!.hasSession('mc-plugin-owned'), isFalse);
    expect(await exited(sleeper), isFalse);
  });

  test('force stop kills the instance JVM immediately', () async {
    if (skipWithoutTmux()) return;
    await create('jvm');
    final Process jvm = await fakeJvm('jvm');
    await tmux!.newSession('mc-plugin-jvm', 'sleep 60');
    File(p.join(runtimeDir, 'jvm.server.pid'))
      ..createSync(recursive: true)
      ..writeAsStringSync('${jvm.pid}\n');

    final Stopwatch elapsed = Stopwatch()..start();
    final CapturedResult stopped = await run(<String>[
      'runtime',
      'stop',
      'jvm',
      '--force',
    ]);
    expect(stopped.exitCode, 0, reason: stopped.stderr);
    expect(await jvm.exitCode.timeout(const Duration(seconds: 2)), isNot(0));
    expect(elapsed.elapsed, lessThan(const Duration(seconds: 3)));
    expect(await tmux!.hasSession('mc-plugin-jvm'), isFalse);
  });

  test(
    'stop reaches a console left in copy mode with a half-typed line',
    () async {
      if (skipWithoutTmux()) return;
      await create('busy');
      await useFakeJava('busy');
      expect(
        (await run(<String>[
          'runtime',
          'start',
          'busy',
          '--no-console',
        ])).exitCode,
        0,
      );
      await waitFor(
        () async => await stateOf('busy') == 'running',
        'state running from the piped log',
      );
      await tmux!.tmux(<String>[
        'send-keys',
        '-t',
        '=mc-plugin-busy:',
        '-l',
        'say hel',
      ]);
      await tmux!.tmux(<String>['copy-mode', '-t', '=mc-plugin-busy:']);

      final CapturedResult stopped = await run(<String>[
        'runtime',
        'stop',
        'busy',
      ]);
      expect(stopped.exitCode, 0, reason: stopped.stderr);
      expect(stopped.stdout, contains('(graceful)'));
      expect(
        File(p.join(runtimeDir, 'busy.log')).readAsStringSync(),
        contains('console: stop'),
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'the all-consoles view drops its keys although its panes held clients',
    () async {
      if (skipWithoutTmux()) return;
      if ((Platform.environment['TMUX'] ?? '').isNotEmpty) {
        markTestSkipped('runs outside tmux');
        return;
      }
      for (final String name in <String>['v1', 'v2']) {
        await create(name);
        await tmux!.newSession('mc-plugin-$name', 'sleep 60');
        // As left behind by an earlier single console.
        await tmux!.tmux(<String>[
          'set-option',
          '-t',
          '=mc-plugin-$name:',
          '@multiplexor-console',
          'on',
        ]);
      }
      bool attached = false;
      // Holds the view's teardown until its panes' nested clients are in,
      // as they are by the time a user leaves the view.
      Future<void> nestedClientsAttached() async {
        if (attached) return;
        attached = true;
        await waitFor(() async {
          final ProcessResult clients = await tmux!.tmux(<String>[
            'list-clients',
            '-F',
            '#{session_name}',
          ]);
          return clients.stdout.toString().trim().split('\n').length >= 2;
        }, 'nested clients in the view panes');
      }

      final NativeCommandService viewing = NativeCommandService(
        context: context,
        consumerService: consumers,
        processExecutor: (String executable, List<String> args) async {
          if (executable == 'tmux' &&
              (args.first == 'list-clients' ||
                  (args.first == 'kill-session' &&
                      args.last.contains('+consoles')))) {
            await nestedClientsAttached();
          }
          return tmux!.run(executable, args);
        },
      );
      addTearDown(viewing.disposeRcon);

      await viewing.execute(<String>['runtime', 'consoles'], stream: false);

      expect(attached, isTrue);
      final String keys = (await tmux!.tmux(<String>[
        'list-keys',
        '-T',
        'root',
      ])).stdout.toString();
      expect(keys, isNot(contains('@multiplexor')));
      expect(await tmux!.hasSession('mc-plugin+consoles'), isFalse);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test('a verified JVM without a visible session is still running', () async {
    if (skipWithoutTmux()) return;
    await create('hidden');
    final Process jvm = await fakeJvm('hidden');
    final File pidFile = File(p.join(runtimeDir, 'hidden.server.pid'))
      ..createSync(recursive: true)
      ..writeAsStringSync('${jvm.pid}\n')
      ..setLastModifiedSync(
        DateTime.now().subtract(const Duration(minutes: 1)),
      );

    final CapturedResult status = await run(<String>[
      'runtime',
      'status',
      'hidden',
    ]);
    expect(status.stdout, contains('[OK] Runtime running: hidden'));
    expect(pidFile.existsSync(), isTrue);
    expect(await stateOf('hidden'), isNot('stopped'));
    expect(pidFile.existsSync(), isTrue);
  });

  test('an unreadable tmux server blocks destructive actions', () async {
    if (skipWithoutTmux()) return;
    await create('blind');
    final Process sleeper = await foreignProcess();
    final File pidFile = File(p.join(runtimeDir, 'blind.server.pid'))
      ..createSync(recursive: true)
      ..writeAsStringSync('${sleeper.pid}\n')
      ..setLastModifiedSync(
        DateTime.now().subtract(const Duration(minutes: 1)),
      );
    final NativeCommandService blind = NativeCommandService(
      context: context,
      consumerService: consumers,
      processExecutor: (String executable, List<String> args) async =>
          executable == 'tmux' && args.first == 'list-panes'
          ? ProcessResult(
              0,
              1,
              '',
              'protocol version mismatch (client 8, server 7)\n',
            )
          : tmux!.run(executable, args),
    );
    addTearDown(blind.disposeRcon);

    for (final List<String> command in <List<String>>[
      <String>['instance', 'reset', 'blind'],
      <String>['instance', 'delete', 'blind'],
      <String>['runtime', 'status', 'blind'],
    ]) {
      final CapturedResult refused = await blind.execute(
        command,
        stream: false,
      );
      expect(refused.exitCode, isNot(0), reason: command.join(' '));
      expect(
        refused.stderr,
        contains('protocol version mismatch'),
        reason: command.join(' '),
      );
    }
    expect(
      Directory(p.join(consumerRoot, 'instances', 'blind')).existsSync(),
      isTrue,
    );
    expect(pidFile.existsSync(), isTrue);
  });

  test('a pid file younger than the clock resolution is kept', () async {
    if (skipWithoutTmux()) return;
    await create('young');
    final File pidFile = File(p.join(runtimeDir, 'young.server.pid'))
      ..createSync(recursive: true)
      ..writeAsStringSync('999999\n')
      ..setLastModifiedSync(
        DateTime.now().subtract(const Duration(seconds: 1)),
      );

    await run(<String>['runtime', 'status', 'young']);
    expect(pidFile.existsSync(), isTrue);
  });

  test('a backup sees a server that started inside the cache window', () async {
    if (skipWithoutTmux()) return;
    await create('cached');
    expect(await stateOf('cached'), 'stopped');
    await tmux!.newSession('mc-plugin-cached', 'sleep 60');

    final CapturedResult backup = await run(<String>[
      'backup',
      'create',
      'cached',
    ]);
    expect(backup.exitCode, 2, reason: backup.stdout);
    expect(backup.stderr, contains('Backup requires a stopped instance'));
  });

  test('a restart marker written after a stop does not relaunch', () async {
    if (skipWithoutTmux()) return;
    await create('late');
    await useFakeJava('late');
    expect((await run(<String>['runtime', 'stop', 'late'])).exitCode, 0);
    // The waiter spawned by the dying JVM wrote its marker late.
    File(p.join(runtimeDir, 'late.restart-pending'))
      ..createSync(recursive: true)
      ..writeAsStringSync('pending\n');

    final CapturedResult resumed = await run(<String>[
      'runtime',
      'resume-restart',
      'late',
    ]);
    expect(resumed.exitCode, 0, reason: resumed.stderr);
    expect(resumed.stdout, contains('Restart cancelled: late'));
    expect(await tmux!.hasSession('mc-plugin-late'), isFalse);

    // A user start supersedes the stop, so its own /restart relaunches.
    expect(
      (await run(<String>[
        'runtime',
        'start',
        'late',
        '--no-console',
      ])).exitCode,
      0,
    );
    await tmux!.tmux(<String>['kill-session', '-t', '=mc-plugin-late']);
    File(p.join(runtimeDir, 'late.restart-pending'))
      ..createSync(recursive: true)
      ..writeAsStringSync('pending\n');
    expect(
      (await run(<String>['runtime', 'resume-restart', 'late'])).exitCode,
      0,
    );
    expect(await tmux!.hasSession('mc-plugin-late'), isTrue);
  });

  test('a stop landing just before the relaunch takes it down', () async {
    if (skipWithoutTmux()) return;
    await create('window');
    await useFakeJava('window');
    File(p.join(runtimeDir, 'window.restart-pending'))
      ..createSync(recursive: true)
      ..writeAsStringSync('pending\n');
    final NativeCommandService racing = NativeCommandService(
      context: context,
      consumerService: consumers,
      javaInspector: (String _) async => 25,
      processExecutor: (String executable, List<String> args) async {
        if (executable == 'tmux' &&
            args.first == 'new-session' &&
            args.contains('mc-plugin-window')) {
          // The stop sees no session yet and only cancels the restart.
          final CapturedResult stop = await run(<String>[
            'runtime',
            'stop',
            'window',
          ]);
          expect(stop.exitCode, 0, reason: stop.stderr);
        }
        return tmux!.run(executable, args);
      },
    );
    addTearDown(racing.disposeRcon);

    final CapturedResult resumed = await racing.execute(<String>[
      'runtime',
      'resume-restart',
      'window',
    ], stream: false);
    expect(resumed.exitCode, 0, reason: resumed.stderr);
    expect(resumed.stdout, contains('Restart cancelled: window'));
    expect(await tmux!.hasSession('mc-plugin-window'), isFalse);
  });

  test(
    'a restart relaunch is dropped once a stop cleared the marker',
    () async {
      if (skipWithoutTmux()) return;
      await create('resume');
      await useFakeJava('resume');

      final CapturedResult cancelled = await run(<String>[
        'runtime',
        'resume-restart',
        'resume',
      ]);
      expect(cancelled.exitCode, 0, reason: cancelled.stderr);
      expect(cancelled.stdout, contains('Restart cancelled: resume'));
      expect(await tmux!.hasSession('mc-plugin-resume'), isFalse);

      File(p.join(runtimeDir, 'resume.restart-pending'))
        ..createSync(recursive: true)
        ..writeAsStringSync('pending\n');
      final CapturedResult resumed = await run(<String>[
        'runtime',
        'resume-restart',
        'resume',
      ]);
      expect(resumed.exitCode, 0, reason: resumed.stderr);
      expect(await tmux!.hasSession('mc-plugin-resume'), isTrue);
    },
  );

  test(
    'a restart waiter does not relaunch after a stop cleared its marker',
    () async {
      if (Platform.isWindows) {
        markTestSkipped('POSIX restart script');
        return;
      }
      await create('again');
      // Generates multiplexor-restart.sh, then fails on the missing launcher.
      await run(<String>['runtime', 'start', 'again', '--no-console']);
      final File script = File(
        p.join(consumerRoot, 'instances', 'again', 'multiplexor-restart.sh'),
      );
      expect(script.existsSync(), isTrue);

      final Directory bin = Directory(p.join(root.path, 'fake-bin'))
        ..createSync();
      final String flag = p.join(root.path, 'session-checked');
      final String marker = p.join(runtimeDir, 'again.restart-pending');
      // The first poll sees the session alive while a stop clears the marker.
      final File fakeTmux = File(p.join(bin.path, 'tmux'))
        ..writeAsStringSync('''#!/bin/sh
if [ ! -f '$flag' ]; then touch '$flag'; rm -f '$marker'; exit 0; fi
exit 1
''');
      await Process.run('chmod', <String>['755', fakeTmux.path]);
      final ProcessResult launched = await Process.run(
        'sh',
        <String>[script.path],
        environment: <String, String>{
          'PATH': '${bin.path}:${Platform.environment['PATH']}',
        },
      );
      expect(launched.exitCode, 0, reason: '${launched.stderr}');

      final File log = File(p.join(runtimeDir, 'again.restart.log'));
      await waitFor(
        () async =>
            log.existsSync() &&
            log.readAsStringSync().contains('Restart cancelled'),
        'waiter to cancel the relaunch',
      );
      expect(log.readAsStringSync(), isNot(contains('main.dart')));
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'a restart waiter honours a stop that finished before its marker',
    () async {
      if (Platform.isWindows) {
        markTestSkipped('POSIX restart script');
        return;
      }
      await create('after');
      await run(<String>['runtime', 'start', 'after', '--no-console']);
      final File script = File(
        p.join(consumerRoot, 'instances', 'after', 'multiplexor-restart.sh'),
      );
      expect(script.existsSync(), isTrue);
      expect((await run(<String>['runtime', 'stop', 'after'])).exitCode, 0);

      final Directory bin = Directory(p.join(root.path, 'fake-bin-after'))
        ..createSync();
      // The session is already gone when the waiter first looks.
      final File fakeTmux = File(p.join(bin.path, 'tmux'))
        ..writeAsStringSync('#!/bin/sh\nexit 1\n');
      await Process.run('chmod', <String>['755', fakeTmux.path]);
      final ProcessResult launched = await Process.run(
        'sh',
        <String>[script.path],
        environment: <String, String>{
          'PATH': '${bin.path}:${Platform.environment['PATH']}',
        },
      );
      expect(launched.exitCode, 0, reason: '${launched.stderr}');

      final File log = File(p.join(runtimeDir, 'after.restart.log'));
      await waitFor(
        () async =>
            log.existsSync() &&
            log.readAsStringSync().contains('Restart cancelled'),
        'waiter to cancel the relaunch',
      );
      expect(log.readAsStringSync(), isNot(contains('main.dart')));
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
