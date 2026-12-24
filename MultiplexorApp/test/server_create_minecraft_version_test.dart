import 'dart:io';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/native_command_service.dart';
import 'package:multiplexor/utils/process_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late ConsumerService consumers;
  late NativeCommandService service;

  setUp(() {
    root = Directory.systemTemp.createTempSync('multiplexor-create-version-');
    final ManagerContext context = ManagerContext(
      rootDir: root.path,
      verbose: false,
    );
    consumers = ConsumerService(context);
    service = NativeCommandService(
      context: context,
      consumerService: consumers,
      processRunner: const _InstallerRunner(),
      javaInspector: (String executable) async => 25,
    );
  });

  tearDown(() {
    service.disposeRcon();
    root.deleteSync(recursive: true);
  });

  File jar(String relative) => File(p.join(root.path, relative))
    ..createSync(recursive: true)
    ..writeAsStringSync('test server bytes');

  Map<String, String> metadata(
    String name, {
    ConsumerProfile profile = ConsumerProfile.plugin,
  }) => <String, String>{
    for (final String line in File(
      p.join(consumers.rootFor(profile), 'instances', name, '.server-source'),
    ).readAsLinesSync())
      if (line.contains('='))
        line.substring(0, line.indexOf('=')): line.substring(
          line.indexOf('=') + 1,
        ),
  };

  Future<void> create(List<String> args) async {
    final CapturedResult result = await service.execute(<String>[
      'server',
      ...args,
    ], stream: false);
    expect(result.exitCode, 0, reason: result.stderr);
  }

  test(
    'explicit Leaf import retains inferred MC before content hashing',
    () async {
      final File source = jar('external/leaf-26.2-96.jar');
      await create(<String>[
        'create',
        'leaf-import',
        '--type',
        'leaf',
        '--jar',
        source.path,
        '--isolated',
      ]);

      final Map<String, String> state = metadata('leaf-import');
      expect(state['mc'], '26.2');
      expect(p.basename(state['jar']!), matches(r'^[a-f0-9]{64}\.jar$'));
    },
  );

  test('explicit mc survives import of an unversioned custom jar', () async {
    final File source = jar('external/server.jar');
    await create(<String>[
      'create',
      'custom-version',
      '--type',
      'custom',
      '--jar',
      source.path,
      '--mc',
      '1.21.11',
      '--isolated',
    ]);

    expect(metadata('custom-version')['mc'], '1.21.11');
  });

  test(
    'a stopped server is listed with the version it was made with',
    () async {
      final File source = jar('external/server.jar');
      for (final (String name, String type, String? version)
          in <(String, String, String?)>[
            ('lobby', 'paper', '26.3'),
            ('build', 'craftbukkit', '26.4'),
            ('mystery', 'custom', null),
          ]) {
        await create(<String>[
          'create',
          name,
          '--type',
          type,
          '--jar',
          source.path,
          if (version != null) ...<String>['--mc', version],
          '--isolated',
        ]);
      }
      final CapturedResult result = await service.execute(<String>[
        'runtime',
        'metrics',
      ], stream: false);
      expect(
        <String, String?>{
          for (final String line in result.stdout.trim().split('\n'))
            line.split('\t').first: MetricSample.fromMetricsTsv(
              line,
              DateTime(2026),
            )!.version,
        },
        <String, String?>{
          'build': 'CraftBukkit 26.4',
          'lobby': 'Paper 26.3',
          'mystery': null,
        },
      );
    },
  );

  test('unknown custom imports do not invent a Minecraft version', () async {
    final File source = jar('external/custom-26.2.jar');
    await create(<String>[
      'create',
      'unknown',
      '--type',
      'custom',
      '--jar',
      source.path,
      '--isolated',
    ]);

    expect(metadata('unknown'), isNot(contains('mc')));
  });

  test('cached creation persists the requested Minecraft version', () async {
    jar('consumers/plugin-consumers/builds/leaf/leaf-26.1.2-73.jar');
    await create(<String>[
      'create',
      'cached',
      '--type',
      'leaf',
      '--mc',
      '26.1.2',
      '--isolated',
    ]);

    expect(metadata('cached')['mc'], '26.1.2');
  });

  test(
    'batch creation persists Minecraft version on every selected type',
    () async {
      jar('consumers/plugin-consumers/builds/leaf/leaf-26.2-96.jar');
      jar('consumers/plugin-consumers/builds/paper/paper-26.2-123.jar');
      await create(<String>[
        'create-many',
        '--types',
        'leaf,paper',
        '--prefix',
        'versions',
        '--mc',
        '26.2',
        '--isolated',
      ]);

      expect(metadata('versions-leaf')['mc'], '26.2');
      expect(metadata('versions-paper')['mc'], '26.2');
    },
  );

  for (final (
        ConsumerProfile profile,
        String type,
        String minecraft,
        String exact,
        String other,
      )
      fixture
      in <(ConsumerProfile, String, String, String, String)>[
        (
          ConsumerProfile.plugin,
          'paper',
          '26.3',
          'paper-26.3-25.jar',
          'paper-26.3.1-30.jar',
        ),
        (
          ConsumerProfile.neoforge,
          'neoforge',
          '26.3',
          'neoforge-26.3.0.7-beta-installer.jar',
          'neoforge-26.3.1.1-beta-installer.jar',
        ),
        (
          ConsumerProfile.neoforge,
          'neoforge',
          '1.21.1',
          'neoforge-21.1.234-installer.jar',
          'neoforge-21.11.35-installer.jar',
        ),
      ]) {
    test(
      '${fixture.$2} cached selection matches ${fixture.$3} exactly',
      () async {
        service.setConsumerOverride(fixture.$1);
        final String cache = p.join(
          p.relative(consumers.rootFor(fixture.$1), from: root.path),
          'builds',
          fixture.$2,
        );
        final File exact = jar(p.join(cache, fixture.$4));
        exact.setLastModifiedSync(DateTime.utc(2026, 1, 1));
        final File other = jar(p.join(cache, fixture.$5));
        other.setLastModifiedSync(DateTime.utc(2026, 2, 1));
        await create(<String>[
          'create',
          'exact-version',
          '--type',
          fixture.$2,
          '--mc',
          fixture.$3,
          '--isolated',
        ]);
        final Map<String, String> state = metadata(
          'exact-version',
          profile: fixture.$1,
        );
        expect(
          state['installer'] ?? state['jar'],
          exact.resolveSymbolicLinksSync(),
        );
        expect(state['mc'], fixture.$3);

        final CapturedResult cacheInfo = await service.execute(<String>[
          'build',
          'cache-info',
          fixture.$2,
          '--mc',
          fixture.$3,
        ], stream: false);
        expect(cacheInfo.exitCode, 0, reason: cacheInfo.stderr);
        expect(cacheInfo.stdout, contains(fixture.$4));
        expect(cacheInfo.stdout, isNot(contains(fixture.$5)));

        exact.deleteSync();
        final CapturedResult absent = await service.execute(<String>[
          'server',
          'create',
          'missing-version',
          '--type',
          fixture.$2,
          '--mc',
          fixture.$3,
          '--isolated',
        ], stream: false);
        expect(absent.exitCode, 2);
        expect(absent.stderr, contains('No cached jar'));
      },
    );
  }

  test('Forge installer imports preserve inferred MC before hashing', () async {
    service.setConsumerOverride(ConsumerProfile.forge);
    final File source = jar('external/forge-1.21.4-54.1.0-installer.jar');
    await create(<String>[
      'create',
      'forge-version',
      '--type',
      'forge',
      '--jar',
      source.path,
      '--isolated',
    ]);

    final Map<String, String> state = metadata(
      'forge-version',
      profile: ConsumerProfile.forge,
    );
    expect(state['launch'], 'argsfile');
    expect(state['mc'], '1.21.4');
    expect(p.basename(state['installer']!), matches(r'^[a-f0-9]{64}\.jar$'));
  });

  test(
    'NeoForge installer creation persists explicit MC independently of loader',
    () async {
      service.setConsumerOverride(ConsumerProfile.neoforge);
      final File source = jar('external/neoforge-21.11.35-installer.jar');
      await create(<String>[
        'create',
        'neoforge-version',
        '--type',
        'neoforge',
        '--jar',
        source.path,
        '--mc',
        '1.21.11',
        '--isolated',
      ]);

      expect(
        metadata('neoforge-version', profile: ConsumerProfile.neoforge)['mc'],
        '1.21.11',
      );
    },
  );
}

final class _InstallerRunner extends ProcessRunner {
  const _InstallerRunner();

  @override
  Future<CapturedResult> runCaptured(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
  }) async {
    expect(executable, 'java');
    expect(arguments, contains('--installServer'));
    File(
        p.join(
          workingDirectory!,
          'libraries',
          Platform.isWindows ? 'win_args.txt' : 'unix_args.txt',
        ),
      )
      ..createSync(recursive: true)
      ..writeAsStringSync('test launch arguments');
    return CapturedResult(exitCode: 0, stdout: '', stderr: '');
  }
}
