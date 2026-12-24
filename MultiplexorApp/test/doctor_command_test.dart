import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/native_command_service.dart';
import 'package:multiplexor/utils/process_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late NativeCommandService service;
  late ConsumerService consumers;
  late Link activeLink;

  Future<Map<String, Map<String, Object?>>> checks(List<String> args) async {
    final CapturedResult result = await service.execute(<String>[
      'doctor',
      ...args,
      '--json',
    ], stream: false);
    final Map<String, Object?> report =
        jsonDecode(result.stdout) as Map<String, Object?>;
    return <String, Map<String, Object?>>{
      for (final Map<String, Object?> check
          in (report['checks']! as List<Object?>).cast<Map<String, Object?>>())
        check['name']! as String: check,
    };
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('multiplexor-doctor-test-');
    final ManagerContext context = ManagerContext(
      rootDir: root.path,
      verbose: false,
    );
    consumers = ConsumerService(context);
    activeLink = Link(p.join(root.path, 'active-instance'));
    service = NativeCommandService(
      context: context,
      consumerService: consumers,
    );
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<String> activate(ConsumerProfile profile, String name) async {
    final Directory instance = Directory(
      p.join(consumers.rootFor(profile), 'instances', name),
    )..createSync(recursive: true);
    service.setConsumerOverride(profile);
    final CapturedResult result = await service.execute(<String>[
      'instance',
      'activate',
      name,
    ], stream: false);
    expect(result.exitCode, 0, reason: result.stderr);
    service.setConsumerOverride(null);
    return instance.path;
  }

  test(
    'a broken active-instance link is fixable and points at the active consumer again',
    () async {
      final String hub = await activate(ConsumerProfile.plugin, 'hub');
      await activate(ConsumerProfile.neoforge, 'modded');
      activeLink.updateSync(p.join(root.path, 'gone'));

      final Map<String, Map<String, Object?>> found = await checks(
        const <String>[],
      );
      expect(
        found['root active-instance link'],
        allOf(containsPair('level', 'WARN'), containsPair('fixable', true)),
      );
      expect(
        found['workspace marker'],
        allOf(containsPair('level', 'WARN'), containsPair('fixable', false)),
      );

      final Map<String, Map<String, Object?>> fixed = await checks(
        const <String>['--fix'],
      );
      expect(
        fixed['root active-instance link'],
        allOf(containsPair('level', 'PASS'), containsPair('fixable', false)),
      );
      expect(activeLink.targetSync(), hub);
    },
    skip: Platform.isWindows ? 'Links need elevation on Windows' : false,
  );
}
