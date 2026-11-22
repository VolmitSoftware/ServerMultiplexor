import 'dart:io';
import 'dart:isolate';

import 'package:multiplexor/services/pterodactyl/pterodactyl_smb_process.dart';
import 'package:test/test.dart';

void main() {
  test(
    'command diagnostics remove terminal control sequences and truncate',
    () {
      final PterodactylSmbCommandResult result = PterodactylSmbCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: '\x1b[2Jdanger\x00${'x' * 1200}',
      );

      expect(result.diagnostic, startsWith('danger'));
      expect(result.diagnostic, isNot(contains('\x1b')));
      expect(result.diagnostic, isNot(contains('\x00')));
      expect(result.diagnostic.length, 1003);
    },
  );

  group('watched commands', () {
    const DartIoPterodactylSmbProcessRunner runner =
        DartIoPterodactylSmbProcessRunner();

    test('stop a command that reports no progress', () async {
      final Stopwatch elapsed = Stopwatch()..start();
      final PterodactylSmbCommandResult result = await runner.runWatched(
        '/bin/sh',
        const <String>['-c', 'echo started >&2; sleep 20'],
        inactivityTimeout: const Duration(milliseconds: 400),
        isProgress: (String line, {required bool stderr}) => false,
      );

      expect(result.timedOut, isTrue);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('started'));
      expect(elapsed.elapsed, lessThan(const Duration(seconds: 10)));
    }, skip: Platform.isWindows);

    test('keep a command alive while it reports progress', () async {
      final PterodactylSmbCommandResult result = await runner.runWatched(
        '/bin/sh',
        const <String>[
          '-c',
          'for i in 1 2 3 4 5 6 7 8; do echo "tick \$i" >&2; sleep 0.15; done; '
              'echo done',
        ],
        inactivityTimeout: const Duration(milliseconds: 500),
        isProgress: (String line, {required bool stderr}) =>
            stderr && line.startsWith('tick'),
      );

      expect(result.timedOut, isFalse);
      expect(result.exitCode, 0);
      expect(result.stdout.trim(), 'done');
      expect(result.stderr, contains('tick 8'));
    }, skip: Platform.isWindows);

    test('keep the end of long stderr output', () async {
      final PterodactylSmbCommandResult result = await runner.runWatched(
        '/bin/sh',
        const <String>[
          '-c',
          'i=0; while [ \$i -lt 8000 ]; do '
              'echo "line \$i padding padding padding" >&2; '
              'i=\$((i+1)); done; echo "last line" >&2; exit 3',
        ],
        inactivityTimeout: const Duration(seconds: 10),
        isProgress: (String line, {required bool stderr}) => true,
      );

      expect(result.exitCode, 3);
      expect(result.stderr, endsWith('last line\n'));
      expect(result.stderr, isNot(contains('line 0 ')));
    }, skip: Platform.isWindows);

    test('report a missing executable like run', () async {
      final PterodactylSmbCommandResult result = await runner.runWatched(
        '/definitely/missing/rclone',
        const <String>[],
        inactivityTimeout: const Duration(seconds: 1),
        isProgress: (String line, {required bool stderr}) => true,
      );

      expect(result.exitCode, 127);
      expect(result.timedOut, isFalse);
    });
  });

  test(
    'detached handles poll process lifetime without reading exitCode',
    () async {
      final DartIoPterodactylSmbProcessRunner runner =
          const DartIoPterodactylSmbProcessRunner();
      final PterodactylSmbProcessHandle handle = await runner.start(
        '/bin/sleep',
        const <String>['2'],
        detached: true,
      );

      expect(
        await handle.waitForExit(const Duration(milliseconds: 20)),
        isNull,
      );
      expect(await handle.waitForExit(const Duration(seconds: 4)), 0);
    },
    skip: Platform.isWindows,
  );

  test('detached process survives the short-lived creator process', () async {
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-detached-process-',
    );
    addTearDown(() {
      if (temporary.existsSync()) temporary.deleteSync(recursive: true);
    });
    final Uri? packageConfig = await Isolate.packageConfig;
    expect(packageConfig, isNotNull);
    final File childScript = File('${temporary.path}/spawn.dart')
      ..writeAsStringSync('''
import 'package:multiplexor/services/pterodactyl/pterodactyl_smb_process.dart';

Future<void> main() async {
  final PterodactylSmbProcessHandle handle =
      await const DartIoPterodactylSmbProcessRunner().start(
    '/bin/sleep',
    const <String>['10'],
    detached: true,
  );
  print(handle.pid);
}
''');

    final ProcessResult creator = await Process.run(
      Platform.resolvedExecutable,
      <String>[
        '--packages=${File.fromUri(packageConfig!).path}',
        childScript.path,
      ],
      runInShell: false,
    );
    expect(creator.exitCode, 0, reason: creator.stderr.toString());
    final int childPid = int.parse(creator.stdout.toString().trim());
    addTearDown(() => Process.killPid(childPid, ProcessSignal.sigkill));

    final ProcessResult alive = await Process.run('ps', <String>[
      '-p',
      '$childPid',
      '-o',
      'command=',
    ], runInShell: false);
    expect(alive.exitCode, 0);
    expect(alive.stdout.toString(), contains('/bin/sleep 10'));

    expect(Process.killPid(childPid), isTrue);
  }, skip: Platform.isWindows);
}
