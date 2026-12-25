import 'dart:io';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/native_command_service.dart';
import 'package:multiplexor/services/recovery_runtime.dart';
import 'package:multiplexor/utils/process_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/fake.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late NativeCommandService service;
  late String instances;
  late Set<int> usedPorts;
  late _FakeRuntime runtime;

  Future<CapturedResult> command(List<String> args) =>
      service.execute(args, stream: false);

  File file(String instance, String name) =>
      File(p.join(instances, instance, name));

  Map<String, String> values(File source) => <String, String>{
    for (final String line in source.readAsLinesSync())
      if (line.contains('='))
        line.substring(0, line.indexOf('=')): line.substring(
          line.indexOf('=') + 1,
        ),
  };

  setUp(() {
    root = Directory.systemTemp.createTempSync('multiplexor-clone-test-');
    final ManagerContext context = ManagerContext(
      rootDir: root.path,
      verbose: true,
    );
    final ConsumerService consumers = ConsumerService(context)
      ..ensureConsumerDirs(ConsumerProfile.plugin);
    instances = p.join(consumers.rootFor(ConsumerProfile.plugin), 'instances');
    file('source', 'world/level.dat')
      ..createSync(recursive: true)
      ..writeAsStringSync('world');
    file(
      'source',
      '.server-source',
    ).writeAsStringSync('type=paper\nmc=1.21.11\nisolated=true\n');
    file('source', 'server.properties').writeAsStringSync(
      'server-port=25565\n'
      'query.port=25565\n'
      'enable-rcon=true\n'
      'rcon.port=35565\n'
      'rcon.password=original\n'
      'motd=My server\n',
    );
    usedPorts = <int>{};
    runtime = _FakeRuntime();
    service = NativeCommandService(
      context: context,
      consumerService: consumers,
      portInUse: (int port) async => usedPorts.contains(port),
      recoveryRuntime: runtime,
      processExecutor: (String exe, List<String> args) async =>
          ProcessResult(0, 0, '', ''),
    );
  });

  tearDown(() => root.deleteSync(recursive: true));

  test('a clone gets its own ports and RCON password', () async {
    usedPorts.add(25566);
    final CapturedResult result = await command(<String>[
      'instance',
      'clone',
      'source',
      'source-copy',
    ]);
    expect(result.exitCode, 0, reason: result.stderr);
    expect(result.stdout, contains('port 25567'));

    final Map<String, String> clone = values(
      file('source-copy', 'server.properties'),
    );
    expect(clone['server-port'], '25567');
    expect(clone['query.port'], '25567');
    expect(clone['rcon.port'], '35567');
    expect(clone['rcon.password'], isNot(anyOf('original', isEmpty)));
    expect(clone['motd'], 'My server');
    expect(file('source-copy', 'world/level.dat').readAsStringSync(), 'world');

    final Map<String, String> source = values(
      file('source', 'server.properties'),
    );
    expect(source['server-port'], '25565');
    expect(source['rcon.password'], 'original');
  });

  test('a clone of a locked server starts unlocked', () async {
    await command(<String>['instance', 'lock', 'source', '--pin', '1234']);
    await command(<String>['instance', 'clone', 'source', 'copy']);
    expect(
      (await command(<String>['instance', 'locked', 'copy'])).stdout.trim(),
      'false',
    );
    expect(
      (await command(<String>['instance', 'locked', 'source'])).stdout.trim(),
      'true',
    );
  });

  test('the styled MOTD names the clone', () async {
    await command(<String>['instance', 'motd-style', 'source']);
    await command(<String>['instance', 'clone', 'source', 'copy']);
    expect(values(file('copy', 'server.properties'))['motd'], contains('copy'));
  });

  test('the styled MOTD is renamed after the server rewrote it', () async {
    await command(<String>['instance', 'motd-style', 'source']);
    final File properties = file('source', 'server.properties');
    properties.writeAsStringSync(
      properties.readAsStringSync().replaceFirst('§r\n', '\n'),
    );
    await command(<String>['instance', 'clone', 'source', 'copy']);
    expect(values(file('copy', 'server.properties'))['motd'], contains('copy'));
  });

  test('links into the source folder point into the clone', () async {
    Link(
      p.join(instances, 'source', 'maps'),
    ).createSync(p.join(instances, 'source', 'world'));
    await command(<String>['instance', 'clone', 'source', 'copy']);
    expect(
      Link(p.join(instances, 'copy', 'maps')).targetSync(),
      p.join(instances, 'copy', 'world'),
    );
  }, skip: Platform.isWindows ? 'Links need elevation on Windows' : false);

  test('a running server cannot be cloned', () async {
    runtime.running.add('source');
    final CapturedResult result = await command(<String>[
      'instance',
      'clone',
      'source',
      'copy',
    ]);
    expect(result.exitCode, isNot(0));
    expect(result.stderr, contains('Stop source before cloning it'));
    expect(Directory(p.join(instances, 'copy')).existsSync(), isFalse);
  });

  test('a clone name cannot leave the instances folder', () async {
    final CapturedResult result = await command(<String>[
      'instance',
      'clone',
      'source',
      '../outside',
    ]);
    expect(result.exitCode, isNot(0));
    expect(
      Directory(p.join(p.dirname(instances), 'outside')).existsSync(),
      isFalse,
    );
  });
}

final class _FakeRuntime extends Fake implements RecoveryRuntime {
  final Set<String> running = <String>{};

  @override
  Future<bool> isRunning(ConsumerProfile profile, String instance) async =>
      running.contains(instance);
}
