@Tags(<String>['project-cli'])
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_build_service.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_model.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory buildRoot;
  late String executable;
  late Directory fixture;
  late ProjectBuildService service;

  setUpAll(() async {
    if (Platform.isWindows) return;
    buildRoot = Directory.systemTemp.createTempSync(
      'multiplexor-limits-build-',
    );
    executable = p.join(buildRoot.path, 'multiplexor');
    ProcessResult compile = await Process.run(
      Platform.resolvedExecutable,
      <String>['compile', 'exe', 'bin/main.dart', '-o', executable],
    );
    expect(compile.exitCode, 0, reason: '${compile.stdout}\n${compile.stderr}');
  });

  tearDownAll(() {
    if (Platform.isWindows) return;
    buildRoot.deleteSync(recursive: true);
  });

  setUp(() {
    fixture = Directory(
      Directory.systemTemp
          .createTempSync('multiplexor-limits-')
          .resolveSymbolicLinksSync(),
    );
    service = ProjectBuildService(
      rootDirectory: p.join(fixture.path, 'workspace'),
    );
  });

  tearDown(() async {
    await _workersExited(service.store.workspace);
    if (service.store.workDirectory.existsSync()) {
      service.store.workDirectory.deleteSync(recursive: true);
    }
    fixture.deleteSync(recursive: true);
  });

  test(
    'reads positive host defaults without writing a settings file',
    () async {
      ProjectBuildLimits defaults = ProjectBuildLimits.defaults();
      List<String> output = <String>[];
      expect(
        await service.command(
          <String>['limits', '--json'],
          output: output.add,
          error: fail,
        ),
        0,
      );
      final response = jsonDecode(output.single) as Map<String, dynamic>;
      expect(response.remove('allocation')['running'], 0);
      expect(response, defaults.toJson());
      expect(defaults.auto, isTrue);
      expect(defaults.jobs, defaults.workers);
      expect(defaults.memoryMiB, greaterThanOrEqualTo(4096));
      expect(defaults.workers, greaterThanOrEqualTo(1));
      expect(defaults.cacheGiB, 40);
      expect(service.store.limitsFile.existsSync(), isFalse);
    },
  );

  test(
    'saves limits across service instances and preserves omitted fields',
    () async {
      expect(
        await service.command(
          <String>[
            'limits',
            '--jobs',
            '3',
            '--memory',
            '12288',
            '--workers',
            '6',
          ],
          output: (_) {},
          error: fail,
        ),
        0,
      );
      ProjectBuildService reopened = ProjectBuildService(
        rootDirectory: service.store.workspace,
      );
      expect(reopened.limits().toJson(), <String, Object?>{
        'schema': 1,
        'jobs': 3,
        'memoryMiB': 12288,
        'workers': 6,
        'cacheGiB': 40,
      });
      expect(
        await reopened.command(
          <String>['limits', '--jobs', '2', '--cache-size', '64'],
          output: (_) {},
          error: fail,
        ),
        0,
      );
      expect(service.limits().toJson(), <String, Object?>{
        'schema': 1,
        'jobs': 2,
        'memoryMiB': 12288,
        'workers': 6,
        'cacheGiB': 64,
      });
    },
  );

  test(
    'automatic sharing clears manual limits while retaining cache size',
    () async {
      for (final args in [
        ['limits', '--workers', '1', '--cache-size', '55'],
        ['limits', '--auto'],
        ['limits', '--mode', 'quiet'],
      ]) {
        expect(await service.command(args, output: (_) {}, error: fail), 0);
      }
      final saved = service.limits();
      expect(saved.mode, ProjectMode.quiet);
      expect(saved.auto, isTrue);
      expect(saved.hasCeilings, isFalse);
      expect(saved.cacheGiB, 55);
      expect(saved.workers, ProjectBuildLimits.defaults().workers);
      expect(projectReadJson(service.store.limitsFile), {
        'schema': 1,
        'auto': true,
        'cacheGiB': 55,
        'mode': 'quiet',
      });
    },
  );

  for (List<String> invalid in <List<String>>[
    <String>['--jobs', '0'],
    <String>['--jobs', '-1'],
    <String>['--jobs', '1.5'],
    <String>['--memory', '0'],
    <String>['--memory', '16G'],
    <String>['--workers', '0'],
    <String>['--cache-size', '0'],
    <String>['--jobs', '2', '--memory', 'invalid'],
  ]) {
    test(
      'rejects ${invalid.join(' ')} without changing saved limits',
      () async {
        projectAtomicJson(
          service.store.limitsFile,
          ProjectBuildLimits(jobs: 4, memoryMiB: 8192, workers: 8).toJson(),
        );
        String before = service.store.limitsFile.readAsStringSync();
        List<String> errors = <String>[];
        expect(
          await service.command(
            <String>['limits', ...invalid],
            output: fail,
            error: errors.add,
          ),
          2,
        );
        expect(errors.single, contains('positive integer'));
        expect(service.store.limitsFile.readAsStringSync(), before);
      },
    );
  }

  for (Map<String, Object?> invalid in <Map<String, Object?>>[
    <String, Object?>{'schema': 2, 'jobs': 1, 'memoryMiB': 8192, 'workers': 2},
    <String, Object?>{'schema': 1, 'jobs': 0, 'memoryMiB': 8192, 'workers': 2},
    <String, Object?>{'schema': 1, 'jobs': 1, 'memoryMiB': -1, 'workers': 2},
    <String, Object?>{
      'schema': 1,
      'jobs': 1,
      'memoryMiB': '8192',
      'workers': 2,
    },
    <String, Object?>{'schema': 1, 'jobs': 1, 'memoryMiB': 8192},
    <String, Object?>{
      'schema': 1,
      'jobs': 1,
      'memoryMiB': 8192,
      'workers': 2,
      'cacheGiB': 0,
    },
  ]) {
    test('rejects malformed persisted limits $invalid', () {
      projectAtomicJson(service.store.limitsFile, invalid);
      expect(service.limits, throwsFormatException);
    });
  }

  test('clearing stored builds leaves only run logs', () async {
    String work = service.store.workDirectory.path;
    for (String path in <String>[
      'gradle-home/caches/module.jar',
      'task-cache/entry.bin',
      'discovery-abc/sources/alpha/build.gradle',
      'runs/run-old/artifacts/alpha/plugin/alpha.jar',
      'runs/run-old/snapshot/alpha/build.gradle',
      'runs/run-old/logs/alpha/plugin.log',
    ]) {
      File(p.join(work, path))
        ..createSync(recursive: true)
        ..writeAsStringSync(path);
    }
    projectAtomicJson(service.store.runFile('run-old'), <String, Object?>{
      'schema': 1,
      'id': 'run-old',
      'status': 'succeeded',
      'createdAt': '2026-01-01T00:00:00.000Z',
      'jobs': <Object?>[],
    });
    expect(await service.clearCache(), isTrue);
    expect(_tree(work), <String>['runs/run-old/logs/alpha/plugin.log']);
    expect(service.store.runs().single['id'], 'run-old');
  });

  test('rejects invalid packaging before creating a run', () async {
    projectAtomicJson(service.store.catalogFile, <String, Object?>{
      'projects': <Object?>[_project(fixture.path, 'alpha')],
    });
    List<String> errors = <String>[];
    expect(
      await service.command(
        <String>['build', 'alpha', '--packaging', 'fast'],
        output: fail,
        error: errors.add,
      ),
      2,
    );
    expect(errors.single, 'Packaging must be local or compact');
    expect(service.store.runs(), isEmpty);
  });

  test(
    'builds selected projects with saved limits, overrides, and stable retry limits',
    () async {
      for (String id in <String>['alpha', 'beta']) {
        Directory source = Directory(p.join(fixture.path, 'sources', id))
          ..createSync(recursive: true);
        File wrapper = File(p.join(source.path, 'gradlew'))
          ..writeAsStringSync(
            '#!/bin/sh\nif [ -f fail.txt ]; then exit 1; fi\nprintf "> Task :build\\n"\n',
          );
        expect(
          Process.runSync('chmod', <String>['755', wrapper.path]).exitCode,
          0,
        );
      }
      File failing = File(p.join(fixture.path, 'sources', 'beta', 'fail.txt'))
        ..writeAsStringSync('fail');
      projectAtomicJson(service.store.catalogFile, <String, Object?>{
        'projects': <Object?>[
          _project(p.join(fixture.path, 'sources'), 'alpha'),
          _project(
            p.join(fixture.path, 'sources'),
            'beta',
            dependencies: <String>['alpha:api'],
          ),
        ],
      });
      projectAtomicJson(
        service.store.limitsFile,
        ProjectBuildLimits(jobs: 2, memoryMiB: 2048, workers: 3).toJson(),
      );
      File stale = File(
        p.join(service.store.workDirectory.path, 'gradle-home', 'stale.bin'),
      )..createSync(recursive: true);
      Map<String, Object?> first = await _runCli(executable, service, <String>[
        'build',
        '--targets',
        'alpha:plugin,beta:plugin',
        '--wait',
        '--json',
      ], exitCode: 1);
      expect(first['status'], 'failed');
      expect(first['targets'], <String>[
        'alpha:plugin',
        'alpha:api',
        'beta:plugin',
      ]);
      expect(first['jobsLimit'], 2);
      expect(first['memoryMiB'], 2048);
      expect(first['workers'], 3);
      expect(first['packaging'], 'compact');
      expect(
        await _settledTree(
          service.store.workDirectory.path,
          'runs/${first['id']}/logs/',
        ),
        isEmpty,
      );
      expect(stale.existsSync(), isFalse);

      failing.deleteSync();
      projectAtomicJson(
        service.store.limitsFile,
        ProjectBuildLimits(jobs: 1, memoryMiB: 4096, workers: 4).toJson(),
      );
      Map<String, Object?> retry = await _runCli(executable, service, <String>[
        'retry',
        first['id'] as String,
        '--wait',
        '--json',
      ]);
      expect(retry['status'], 'succeeded');
      expect(retry['retryOf'], first['id']);
      expect(retry['targets'], <String>['alpha:api', 'beta:plugin']);
      Map<String, Object?> reused = projectObject(
        (retry['jobs'] as List<Object?>).first,
      );
      expect(reused['reusedFrom'], first['id']);
      expect(retry['jobsLimit'], 2);
      expect(retry['memoryMiB'], 2048);
      expect(retry['workers'], 3);
      expect(retry['packaging'], 'compact');

      failing.writeAsStringSync('fail');
      Map<String, Object?> overridden =
          await _runCli(executable, service, <String>[
            'build',
            '--targets',
            'beta:plugin',
            '--packaging',
            'local',
            '--jobs',
            '1',
            '--memory',
            '1024',
            '--workers',
            '2',
            '--wait',
            '--json',
          ], exitCode: 1);
      expect(overridden['status'], 'failed');
      expect(overridden['targets'], <String>['alpha:api', 'beta:plugin']);
      expect(overridden['jobsLimit'], 1);
      expect(overridden['memoryMiB'], 1024);
      expect(overridden['workers'], 2);
      expect(overridden['packaging'], 'local');
      failing.deleteSync();
      Map<String, Object?> localRetry = await _runCli(
        executable,
        service,
        <String>['retry', overridden['id'] as String, '--wait', '--json'],
      );
      expect(localRetry['packaging'], 'local');
      expect(localRetry['status'], 'succeeded');
      Map<String, Object?> compactRetry =
          await _runCli(executable, service, <String>[
            'retry',
            overridden['id'] as String,
            '--packaging',
            'compact',
            '--wait',
            '--json',
          ]);
      expect(compactRetry['packaging'], 'compact');
      expect(compactRetry['status'], 'succeeded');
      ProcessResult nothing = await Process.run(
        executable,
        <String>[
          '--root',
          service.store.workspace,
          'projects',
          'retry',
          compactRetry['id'] as String,
        ],
        environment: <String, String>{...Platform.environment}
          ..remove('GIT_CONFIG_COUNT'),
        includeParentEnvironment: false,
      );
      expect(nothing.exitCode, 2);
      expect('${nothing.stderr}', contains('nothing to retry'));
      expect(service.limits().toJson(), <String, Object?>{
        'schema': 1,
        'jobs': 1,
        'memoryMiB': 4096,
        'workers': 4,
        'cacheGiB': 40,
      });
    },
    skip: Platform.isWindows ? 'Uses a POSIX fixture wrapper' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a reused target is copied to its destination again',
    () async {
      Directory source = Directory(p.join(fixture.path, 'sources', 'alpha'))
        ..createSync(recursive: true);
      File wrapper = File(p.join(source.path, 'gradlew'))
        ..writeAsStringSync(
          '#!/bin/sh\nmkdir -p build/libs\nprintf jar > build/libs/alpha.jar\n',
        );
      expect(
        Process.runSync('chmod', <String>['755', wrapper.path]).exitCode,
        0,
      );
      Map<String, Object?> project = _project(
        p.join(fixture.path, 'sources'),
        'alpha',
      );
      project['targets'] = <Object?>[
        <String, Object?>{
          'id': 'plugin',
          'tasks': <String>['build'],
          'memoryMiB': 512,
          'workers': 1,
          'artifacts': <Object?>[
            <String, Object?>{
              'path': 'build/libs/alpha.jar',
              'role': 'runtime',
              'platforms': <String>['plugin'],
              'minecraftVersions': <String>['26.3'],
            },
          ],
        },
      ];
      projectAtomicJson(service.store.catalogFile, <String, Object?>{
        'projects': <Object?>[project],
      });
      Directory plugins = Directory(p.join(fixture.path, 'plugins'));
      expect(
        await service.command(
          <String>['destination', 'plugins', '--path', plugins.path],
          output: (String line) {},
          error: fail,
        ),
        0,
      );
      File delivered = File(p.join(plugins.path, 'alpha.jar'));
      Future<Map<String, Object?>> build() async => projectObject(
        ((await _runCli(executable, service, <String>[
                  'build',
                  'alpha',
                  '--target',
                  'plugin',
                  '--changed',
                  '--wait',
                  '--json',
                ]))['jobs']
                as List<Object?>)
            .single,
      );
      List<Object?> actions(Map<String, Object?> job) => <Object?>[
        for (Object? delivery in job['deliveries'] as List<Object?>)
          for (Object? action
              in projectObject(delivery)['actions'] as List<Object?>)
            projectObject(action)['action'],
      ];

      Map<String, Object?> first = await build();
      expect(first['reusedFrom'], isNull);
      expect(delivered.readAsStringSync(), 'jar');

      delivered.deleteSync();
      Map<String, Object?> missing = await build();
      expect(missing['reusedFrom'], isNotNull);
      expect(missing['deliveryStatus'], 'succeeded');
      expect(actions(missing), <String>['install']);
      expect(delivered.readAsStringSync(), 'jar');

      DateTime old = DateTime.utc(2020);
      delivered.setLastModifiedSync(old);
      Map<String, Object?> identical = await build();
      expect(identical['reusedFrom'], isNotNull);
      expect(identical['deliveryStatus'], 'succeeded');
      expect(actions(identical), <String>['replace']);
      expect(delivered.readAsStringSync(), 'jar');
      expect(delivered.lastModifiedSync().isAfter(old), isTrue);
      expect(
        identical['currentTask'],
        'Sources unchanged; copied the last build to its destinations',
      );
    },
    skip: Platform.isWindows ? 'Uses a POSIX fixture wrapper' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'the active worker takes independent runs and respects competing CPU load',
    () async {
      Directory source = Directory(p.join(fixture.path, 'sources', 'alpha'))
        ..createSync(recursive: true);
      File gate = File(p.join(fixture.path, 'gate'));
      File wrapper = File(p.join(source.path, 'gradlew'))
        ..writeAsStringSync(
          '#!/bin/sh\nwhile [ ! -f "${gate.path}" ]; do sleep 0.1; done\nprintf "> Task :build\\n"\n',
        );
      expect(
        Process.runSync('chmod', <String>['755', wrapper.path]).exitCode,
        0,
      );
      projectAtomicJson(service.store.catalogFile, <String, Object?>{
        'projects': <Object?>[
          _project(p.join(fixture.path, 'sources'), 'alpha'),
        ],
      });
      Future<String> start(String target) async {
        ProcessResult result = await Process.run(
          executable,
          <String>[
            '--root',
            service.store.workspace,
            'projects',
            'build',
            '--targets',
            'alpha:$target',
            '--json',
          ],
          environment: <String, String>{...Platform.environment}
            ..remove('GIT_CONFIG_COUNT'),
          includeParentEnvironment: false,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return projectObject(jsonDecode('${result.stdout}'))['id'] as String;
      }

      String first = await start('plugin');
      DateTime deadline = DateTime.now().add(const Duration(seconds: 30));
      while (projectReadJson(service.store.runFile(first))['status'] !=
          'running') {
        expect(DateTime.now().isBefore(deadline), isTrue);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      String second = await start('api');
      try {
        deadline = DateTime.now().add(const Duration(seconds: 30));
        while (true) {
          final run = projectReadJson(service.store.runFile(second));
          final job = projectObject((run['jobs'] as List).single);
          if (job['status'] == 'running') break;
          // The first build holds its cores and memory until it has shown
          // what it uses.
          if (job['waitReason'] case final String reason) {
            final allocation = projectObject(
              projectReadJson(service.store.workerFile)['allocation'],
            );
            if (projectObject(allocation['waiting'])[reason] == 1) {
              expect(<String>[
                'waiting for cores',
                'waiting for other programs',
                'waiting for memory',
              ], contains(reason));
              expect(allocation['running'], 1);
              expect(allocation['ready'], 1);
              expect(run['status'], 'running');
              expect(job['status'], 'queued');
              break;
            }
          }
          expect(
            DateTime.now().isBefore(deadline),
            isTrue,
            reason: service.store.runFile(second).readAsStringSync(),
          );
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(
          projectReadJson(service.store.runFile(first))['status'],
          'running',
        );
      } finally {
        gate.writeAsStringSync('open');
      }
      deadline = DateTime.now().add(const Duration(seconds: 60));
      while ([first, second].any(
        (id) =>
            projectReadJson(service.store.runFile(id))['status'] != 'succeeded',
      )) {
        expect(
          DateTime.now().isBefore(deadline),
          isTrue,
          reason: service.store.runFile(second).readAsStringSync(),
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(
        projectReadJson(service.store.runFile(first))['status'],
        'succeeded',
      );
    },
    skip: Platform.isWindows ? 'Uses a POSIX fixture wrapper' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'retry builds current sources when the previous run stopped before capture',
    () async {
      Directory source = Directory(p.join(fixture.path, 'sources', 'alpha'))
        ..createSync(recursive: true);
      File wrapper = File(p.join(source.path, 'gradlew'))
        ..writeAsStringSync('#!/bin/sh\nprintf "> Task :build\\n"\n');
      expect(
        Process.runSync('chmod', <String>['755', wrapper.path]).exitCode,
        0,
      );
      Map<String, Object?> project = _project(
        p.join(fixture.path, 'sources'),
        'alpha',
      );
      projectAtomicJson(service.store.catalogFile, <String, Object?>{
        'projects': <Object?>[project],
      });
      projectAtomicJson(service.store.runFile('run-stopped'), <String, Object?>{
        'schema': 1,
        'id': 'run-stopped',
        'status': 'failed',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'projects': <Object?>[project],
        'targets': <String>['alpha:plugin'],
        'jobs': <Object?>[
          <String, Object?>{
            'key': 'alpha:plugin',
            'project': 'alpha',
            'target': 'plugin',
            'status': 'blocked',
            'artifacts': <Object?>[],
            'error': 'Worker stopped during capture',
          },
        ],
        'jobsLimit': 1,
        'memoryMiB': 1024,
        'workers': 1,
        'packaging': 'local',
        'changed': true,
        'sourceHashes': null,
        'error': 'Worker stopped during capture',
      });
      Map<String, Object?> retry = await _runCli(executable, service, <String>[
        'retry',
        'run-stopped',
        '--wait',
        '--json',
      ]);
      expect(retry['status'], 'succeeded');
      expect(retry['retryOf'], 'run-stopped');
      expect(retry['changed'], isTrue);
      expect(retry['packaging'], 'local');
      expect(projectObject(retry['sourceHashes']).keys, <String>['alpha']);
    },
    skip: Platform.isWindows ? 'Uses a POSIX fixture wrapper' : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

/// Waits for every worker of [workspace] to exit. Each build starts one, and a
/// worker that waited for another's lock writes its state after that one ends.
Future<void> _workersExited(String workspace) async {
  if (Platform.isWindows) return;
  final DateTime deadline = DateTime.now().add(const Duration(seconds: 30));
  while (true) {
    final ProcessResult found = await Process.run('pgrep', <String>[
      '-f',
      workspace,
    ]);
    if (found.exitCode == 1) return;
    if (found.exitCode != 0 || DateTime.now().isAfter(deadline)) {
      fail('Workers still running: ${found.stdout}${found.stderr}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

Map<String, Object?> _project(
  String root,
  String id, {
  List<String> dependencies = const <String>[],
}) => <String, Object?>{
  'schema': 1,
  'id': id,
  'name': id,
  'sourceDependencies': <String>[],
  'sourceRoot': root,
  'relativePath': id,
  'targets': <Object?>[
    for (String target in <String>['plugin', 'api', 'unused'])
      <String, Object?>{
        'id': target,
        'tasks': <String>['build'],
        'memoryMiB': 512,
        'workers': 1,
        'dependsOn': target == 'plugin' ? dependencies : <String>[],
        'artifacts': <Object?>[],
      },
  ],
};

List<String> _tree(String root) {
  List<String> files = <String>[
    for (FileSystemEntity entry in Directory(
      root,
    ).listSync(recursive: true, followLinks: false))
      if (entry is! Directory)
        p.posix.joinAll(p.split(p.relative(entry.path, from: root))),
  ]..sort();
  return files;
}

Future<List<String>> _settledTree(String root, String kept) async {
  DateTime deadline = DateTime.now().add(const Duration(seconds: 30));
  while (true) {
    List<String> remaining = _tree(root)
        .where(
          (String path) =>
              !path.startsWith(kept) &&
              !<String>[
                'workspaces/',
                'artifacts/',
                'source-index/',
              ].any(path.startsWith),
        )
        .toList();
    if (remaining.isEmpty || DateTime.now().isAfter(deadline)) {
      return remaining;
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

Future<Map<String, Object?>> _runCli(
  String executable,
  ProjectBuildService service,
  List<String> arguments, {
  int exitCode = 0,
}) async {
  ProcessResult result = await Process.run(
    executable,
    <String>['--root', service.store.workspace, 'projects', ...arguments],
    environment: <String, String>{...Platform.environment}
      ..remove('GIT_CONFIG_COUNT'),
    includeParentEnvironment: false,
  );
  expect(
    result.exitCode,
    exitCode,
    reason: '${result.stderr}\n${result.stdout}',
  );
  Map<String, Object?> response = projectObject(jsonDecode('${result.stdout}'));
  return projectReadJson(service.store.runFile(response['id'] as String));
}
