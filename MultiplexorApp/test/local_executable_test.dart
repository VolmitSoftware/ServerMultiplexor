@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory buildRoot;
  late String executable;
  late Directory root;

  setUpAll(() async {
    buildRoot = Directory.systemTemp.createTempSync('multiplexor-cli-build-');
    executable = p.join(
      buildRoot.path,
      Platform.isWindows ? 'multiplexor.exe' : 'multiplexor',
    );
    final ProcessResult compile = await Process.run(
      Platform.resolvedExecutable,
      <String>['compile', 'exe', 'bin/main.dart', '-o', executable],
    );
    expect(compile.exitCode, 0, reason: '${compile.stdout}\n${compile.stderr}');
  });
  tearDownAll(() => buildRoot.deleteSync(recursive: true));

  setUp(() {
    root = Directory.systemTemp.createTempSync('multiplexor-cli-test-');
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<ProcessResult> run(List<String> args) => Process.run(
    executable,
    <String>['--root', root.path, ...args],
    environment: <String, String>{
      'JVM_ARGS': '',
      'JVM_PROFILE': '',
      'HEAP_SIZE': '',
      'JAVA_EXECUTABLE': '',
    },
  );

  test(
    'snapshot labels each server by consumer without changing CLI profile',
    () async {
      for (final String profile in <String>['plugin', 'forge']) {
        final ProcessResult create = await run(<String>[
          '--consumer',
          profile,
          'instance',
          'create',
          'demo',
          '--isolated',
        ]);
        expect(create.exitCode, 0, reason: '${create.stderr}');
        final ProcessResult port = await run(<String>[
          '--consumer',
          profile,
          'instance',
          'port',
          'demo',
          profile == 'plugin' ? '25571' : '25572',
        ]);
        expect(port.exitCode, 0, reason: '${port.stderr}');
        final ProcessResult activate = await run(<String>[
          '--consumer',
          profile,
          'instance',
          'activate',
          'demo',
        ]);
        expect(activate.exitCode, 0, reason: '${activate.stderr}');
      }
      final ProcessResult frame = await run(<String>[
        '--consumer',
        'fabric',
        'runtime',
        'watch',
        '--once',
      ]);
      expect(frame.exitCode, 0, reason: '${frame.stderr}');
      final String output = frame.stdout.toString();
      final servers = output.split('\n').where((line) => line.contains('demo'));
      expect(servers, hasLength(2));
      expect(servers.first, matches(r'demo\s+\[PLUGIN\].*25571'));
      expect(servers.last, matches(r'demo\s+\[FORGE\].*25572'));
      expect(output, isNot(contains('[FABRIC]')));
      expect(output, isNot(contains('[NEOFORGE]')));
      expect(output, contains('PRIMARY'));
      expect(output, contains('+ NEW'));
      expect(output, isNot(contains('Create first server')));
      expect(output, isNot(contains('\u001b')));
      expect((await run(<String>['consumer', 'current'])).stdout, 'plugin\n');
    },
  );

  test(
    'source executable update commands do not bootstrap or replace anything',
    () async {
      final ProcessResult status = await run(<String>['update', 'status']);
      expect(status.exitCode, 0, reason: '${status.stderr}');
      expect(status.stdout, contains('Source build'));
      final ProcessResult install = await run(<String>['update']);
      expect(install.exitCode, 2);
      expect(install.stderr, contains('requires a compiled release'));
      final ProcessResult invalid = await run(<String>[
        'update',
        'check',
        '--install',
      ]);
      expect(invalid.exitCode, 2);
      expect(root.listSync(), isEmpty);
      final ProcessResult help = await run(<String>['help', 'update']);
      expect(help.exitCode, 0);
      expect(help.stdout, contains('update auto [on|off]'));
    },
  );

  test(
    'positional clone reaches the same implementation as named clone',
    () async {
      final ProcessResult create = await run(<String>[
        'instance',
        'create',
        'source',
        '--isolated',
      ]);
      expect(create.exitCode, 0, reason: '${create.stderr}');
      final String instances = p.join(
        root.path,
        'consumers',
        'plugin-consumers',
        'instances',
      );
      File(
        p.join(instances, 'source', 'marker.txt'),
      ).writeAsStringSync('source contents');
      for (final List<String> args in <List<String>>[
        <String>['source', 'positional'],
        <String>['--source', 'source', '--target', 'named'],
      ]) {
        final ProcessResult clone = await run(<String>[
          'instance',
          'clone',
          ...args,
        ]);
        expect(clone.exitCode, 0, reason: '${clone.stderr}');
      }
      expect(
        File(p.join(instances, 'positional', 'marker.txt')).readAsStringSync(),
        'source contents',
      );
      expect(
        File(p.join(instances, 'named', 'marker.txt')).readAsStringSync(),
        'source contents',
      );
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test(
    'invalid options exit 2 and cannot create an instance',
    () async {
      for (final List<String> args in <List<String>>[
        <String>['instance', 'create', 'typo', '--isolate'],
        <String>['server', 'create', 'missing', '--mc'],
      ]) {
        final ProcessResult result = await run(args);
        expect(
          result.exitCode,
          2,
          reason: '${result.stdout}\n${result.stderr}',
        );
        expect(result.stderr, contains('[ERROR]'));
      }
      final Directory instances = Directory(
        p.join(root.path, 'consumers', 'plugin-consumers', 'instances'),
      );
      expect(instances.listSync(), isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test(
    'per-instance runtime tuning survives executable dispatch',
    () async {
      expect(
        (await run(<String>[
          'instance',
          'create',
          'demo',
          '--isolated',
        ])).exitCode,
        0,
      );
      final ProcessResult set = await run(<String>[
        'runtime',
        'settings',
        'set-heap',
        '6G',
        '--instance=demo',
      ]);
      expect(set.exitCode, 0, reason: '${set.stderr}');
      final ProcessResult show = await run(<String>[
        'runtime',
        'settings',
        'show',
        '--instance',
        'demo',
      ]);
      expect(show.exitCode, 0, reason: '${show.stderr}');
      expect(show.stdout, contains('6G'));
      expect(show.stdout, contains('demo'));
      final ProcessResult defaults = await run(<String>[
        'runtime',
        'settings',
        'show',
      ]);
      expect(defaults.exitCode, 0, reason: '${defaults.stderr}');
      expect(defaults.stdout, contains('4G'));
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
