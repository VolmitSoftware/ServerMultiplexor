@TestOn('!windows')
library;

import 'dart:io';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/native_command_service.dart';
import 'package:multiplexor/utils/process_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The CLI run as a child process: its environment is the only way to put
/// it inside another tmux server. TMUX_TMPDIR moves the default server into
/// a temp directory, so the user's own server is never contacted.
void main() {
  test(
    'servers are found on the default tmux server from inside another one',
    () async {
      try {
        if ((await Process.run('tmux', <String>['-V'])).exitCode != 0) {
          markTestSkipped('tmux is unavailable');
          return;
        }
      } on ProcessException {
        markTestSkipped('tmux is unavailable');
        return;
      }
      final Directory root = Directory.systemTemp.createTempSync('mx-env-');
      // Short: a socket path must fit in sun_path.
      final Directory sockets = Directory.systemTemp.createTempSync('mx');
      final Map<String, String> outside = <String, String>{
        'TMUX_TMPDIR': sockets.path,
        'TMUX': '',
      };
      Future<ProcessResult> defaultTmux(List<String> args) =>
          Process.run('tmux', args, environment: outside);
      addTearDown(() async {
        await defaultTmux(<String>['kill-server']);
        root.deleteSync(recursive: true);
        sockets.deleteSync(recursive: true);
      });

      final ManagerContext context = ManagerContext(
        rootDir: root.path,
        verbose: false,
      );
      final ConsumerService consumers = ConsumerService(context);
      final NativeCommandService service = NativeCommandService(
        context: context,
        consumerService: consumers,
        processExecutor: (String executable, List<String> args) =>
            executable == 'tmux'
            ? defaultTmux(args)
            : Process.run(executable, args),
      );
      addTearDown(service.disposeRcon);
      final CapturedResult created = await service.execute(<String>[
        'instance',
        'create',
        'ext',
        '--isolated',
      ], stream: false);
      expect(created.exitCode, 0, reason: created.stderr);
      expect(consumers.rootFor(ConsumerProfile.plugin), startsWith(root.path));
      final ProcessResult session = await defaultTmux(<String>[
        'new-session',
        '-d',
        '-s',
        'mc-plugin-ext',
        'sleep 60',
      ]);
      expect(session.exitCode, 0, reason: '${session.stderr}');

      final ProcessResult status = await Process.run(
        Platform.resolvedExecutable,
        <String>[
          'run',
          'bin/main.dart',
          '--root',
          root.path,
          '--consumer',
          'plugin',
          'runtime',
          'status',
          'ext',
        ],
        environment: <String, String>{
          'TMUX_TMPDIR': sockets.path,
          'TMUX': '${p.join(sockets.path, 'work')},1,0',
        },
      );
      expect(
        status.stdout,
        contains('[OK] Runtime running: ext'),
        reason: '${status.stdout}\n${status.stderr}',
      );
    },
    timeout: const Timeout(Duration(seconds: 120)),
  );
}
