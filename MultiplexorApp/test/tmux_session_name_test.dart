import 'dart:io';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/native_command_service.dart';
import 'package:multiplexor/utils/process_runner.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late NativeCommandService service;

  setUp(() {
    root = Directory.systemTemp.createTempSync('multiplexor-session-name-');
    final ManagerContext context = ManagerContext(
      rootDir: root.path,
      verbose: false,
    );
    final ConsumerService consumers = ConsumerService(context)
      ..ensureConsumerDirs(ConsumerProfile.plugin);
    service = NativeCommandService(
      context: context,
      consumerService: consumers,
    );
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  test(
    Platform.isWindows
        ? 'Windows hosts allow names that would share a tmux session'
        : 'refuses an instance whose tmux session another one already uses',
    () async {
      final CapturedResult first = await service.execute(<String>[
        'instance',
        'create',
        'leaf-26.3',
      ], stream: false);
      expect(first.exitCode, 0, reason: first.stderr);

      final CapturedResult clash = await service.execute(<String>[
        'instance',
        'create',
        'leaf-26-3',
      ], stream: false);

      if (Platform.isWindows) {
        expect(clash.exitCode, 0, reason: clash.stderr);
        return;
      }
      expect(clash.exitCode, 2);
      expect(clash.stderr, contains('leaf-26.3'));
      expect(clash.stderr, contains('mc-plugin-leaf-26-3'));
    },
  );
}
