import 'dart:io';

import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_deployment.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_host.dart';
import 'package:multiplexor/services/projects/project_model.dart';
import 'package:multiplexor/services/projects/project_source.dart';
import 'package:multiplexor/services/projects/project_store.dart';
import 'package:multiplexor/services/projects/project_worker.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory fixture;
  late Directory source;
  late ProjectStore store;

  setUp(() {
    fixture = Directory(
      Directory.systemTemp
          .createTempSync('multiplexor-project-reuse-')
          .resolveSymbolicLinksSync(),
    );
    store = ProjectStore(p.join(fixture.path, 'workspace'));
    store.directory.createSync(recursive: true);
    source = Directory(p.join(fixture.path, 'sources', 'app'))
      ..createSync(recursive: true);
    File(p.join(source.path, 'input.txt')).writeAsStringSync('input');
    File(
      p.join(source.path, 'build.gradle'),
    ).writeAsStringSync("implementation 'com.example:library:1.0'");
    File wrapper = File(p.join(source.path, 'gradlew'))
      ..writeAsStringSync('''#!/bin/sh
printf x >> '${fixture.path}/builds'
while [ "\$#" -gt 0 ]; do
  if [ "\$1" = '--init-script' ]; then cat "\$2"; fi
  shift
done
mkdir -p build
cat input.txt > build/app.jar
''');
    Process.runSync('chmod', <String>['755', wrapper.path]);
  });

  tearDown(() {
    if (store.workDirectory.existsSync()) {
      store.workDirectory.deleteSync(recursive: true);
    }
    fixture.deleteSync(recursive: true);
  });

  int builds() {
    File count = File(p.join(fixture.path, 'builds'));
    return count.existsSync() ? count.lengthSync() : 0;
  }

  Map<String, Object?> runFor(
    String id, {
    ProjectSource? from,
    Map<String, Object?> options = const <String, Object?>{},
  }) {
    BuildProject project = BuildProject.fromJson(<String, Object?>{
      'schema': 1,
      'id': 'app',
      'name': 'App',
      'sourceDependencies': <String>[],
      'sourceInputs': <String>[],
      'sourceRoot': p.dirname(source.path),
      'relativePath': 'app',
      'targets': <Object?>[
        <String, Object?>{
          'id': 'one',
          'tasks': <String>['assemble'],
          'arguments': <String>[],
          'java': 25,
          'dependsOn': <String>[],
          'artifacts': <Object?>[
            <String, Object?>{
              'path': 'build/app.jar',
              'role': 'runtime',
              'platforms': <String>['plugin'],
              'minecraftVersions': <String>[],
            },
          ],
        },
      ],
    });
    if (from != null) project = project.withSource(from);
    return <String, Object?>{
      'schema': 1,
      'id': id,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'status': 'queued',
      'projects': <Object?>[project.toJson()],
      'targets': <String>['app:one'],
      'jobsLimit': 2,
      'memoryMiB': 2048,
      'workers': 2,
      'jobs': <Object?>[
        <String, Object?>{
          'key': 'app:one',
          'project': 'app',
          'target': 'one',
          'status': 'queued',
          'artifacts': <Object?>[],
        },
      ],
      ...options,
    };
  }

  Future<ProjectHostSample> idle(Set<int> _) async =>
      const ProjectHostSample(4, 16384, 12000, false, 0, <int, int>{});

  /// Builds app:one and returns its finished job.
  Future<Map<String, Object?>> build(
    String id, {
    ProjectSource? from,
    Map<String, Object?> options = const <String, Object?>{},
    Future<ProjectHostSample> Function(Set<int>)? host,
  }) async {
    Map<String, Object?> run = runFor(id, from: from, options: options);
    await ProjectWorker(store, run, probe: host ?? idle).execute();
    Map<String, Object?> job = projectObject(
      (run['jobs'] as List<Object?>).single,
    );
    expect(job['status'], 'succeeded', reason: '${run['error'] ?? job}');
    return job;
  }

  String git(List<String> arguments) {
    ProcessResult result = Process.runSync(
      'git',
      <String>[
        '-c',
        'user.name=Test',
        '-c',
        'user.email=test@example.invalid',
        '-c',
        'commit.gpgsign=false',
        ...arguments,
      ],
      workingDirectory: source.path,
      environment: projectGitTestEnvironment(),
      includeParentEnvironment: false,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return '${result.stdout}'.trim();
  }

  void commitWithBranch(String branch) {
    git(<String>['init', '-q', '-b', 'main']);
    git(<String>['add', '.']);
    git(<String>['commit', '-q', '-m', 'first']);
    git(<String>['branch', branch]);
  }

  Map<String, Object?> artifactOf(Map<String, Object?> job) =>
      projectObject((job['artifacts'] as List<Object?>).single);

  test('an unchanged target takes its last build unless told not to', () async {
    expect((await build('first'))['reusedFrom'], isNull);
    Map<String, Object?> second = await build('second');
    expect(second['reusedFrom'], 'first');
    expect(second['startedAt'], isNotNull);
    expect(second['finishedAt'], isNotNull);
    expect(
      File(second['logPath'] as String).readAsStringSync(),
      contains('first'),
    );
    expect(builds(), 1);

    Map<String, Object?> forced = await build(
      'forced',
      options: <String, Object?>{'rebuild': true},
    );
    expect(forced['reusedFrom'], isNull);
    expect(builds(), 2);

    File(p.join(source.path, 'input.txt')).writeAsStringSync('edited');
    Map<String, Object?> edited = await build('edited');
    expect(edited['reusedFrom'], isNull);
    expect(
      File(artifactOf(edited)['file'] as String).readAsStringSync(),
      'edited',
    );
    expect(builds(), 3);
  }, skip: Platform.isWindows);

  test('a snapshot in the build files blocks reuse by default', () async {
    File(
      p.join(source.path, 'build.gradle'),
    ).writeAsStringSync("implementation 'com.example:library:1.0-SNAPSHOT'");
    await build('first');
    Map<String, Object?> second = await build('second');
    expect(second['reusedFrom'], isNull);
    expect(second['reuseBlockedBy'], 'app/build.gradle');
    expect(builds(), 2);
    Map<String, Object?> trusted = await build(
      'trusted',
      options: <String, Object?>{'changed': true},
    );
    expect(trusted['reusedFrom'], 'second');
    expect(trusted['reuseBlockedBy'], isNull);
    expect(builds(), 2);
  }, skip: Platform.isWindows);

  test('a build from another source folder is reused', () async {
    commitWithBranch('release');
    ProjectSource release = ProjectSource.branch('release');
    await build('working');
    Map<String, Object?> branch = await build('branch', from: release);
    expect(branch['reusedFrom'], 'working');
    expect(builds(), 1);
    String own = store
        .artifactDirectory('app', 'one', source: release.key)
        .path;
    Map<String, Object?> artifact = artifactOf(branch);
    expect(p.isWithin(own, artifact['file'] as String), isTrue);
    expect(File(artifact['file'] as String).readAsStringSync(), 'input');
    expect(projectObject(artifact['buildSource'])['key'], release.key);
    expect(
      store.retainedRecord('app', 'one', source: release.key)!['runId'],
      'working',
    );

    // A damaged copy is never passed on.
    Map<String, Object?> kept = store.retainedRecord('app', 'one')!;
    File(
      projectObject((kept['artifacts'] as List<Object?>).single)['file']
          as String,
    ).writeAsStringSync('INPUT');
    git(<String>['branch', 'other']);
    store.discard(store.artifactDirectory('app', 'one', source: release.key));
    Map<String, Object?> other = await build(
      'other',
      from: ProjectSource.branch('other'),
    );
    expect(other['reusedFrom'], isNull);
    expect(builds(), 2);
  }, skip: Platform.isWindows);

  test('a build that reads its branch name stays in its own folder', () async {
    File(p.join(source.path, 'build.gradle')).writeAsStringSync(
      "commandLine 'git', 'rev-parse', '--abbrev-ref', 'HEAD'",
    );
    commitWithBranch('release');
    await build('working');
    ProjectSource release = ProjectSource.branch('release');
    expect((await build('branch', from: release))['reusedFrom'], isNull);
    expect(builds(), 2);
    expect((await build('again', from: release))['reusedFrom'], 'branch');
    expect(builds(), 2);
  }, skip: Platform.isWindows);

  test('reuse does not wait for a share of a busy machine', () async {
    await build('first');
    Map<String, Object?> second = await build(
      'second',
      host: (_) async =>
          const ProjectHostSample(4, 16384, 100, true, 100, <int, int>{}),
    );
    expect(second['reusedFrom'], 'first');
    expect(second['allocation'], isNull);
  }, skip: Platform.isWindows);

  test('held builds do not deliver a reused jar either', () async {
    await build('first');
    projectAtomicJson(
      store.limitsFile,
      ProjectBuildLimits(
        jobs: 2,
        memoryMiB: 2048,
        workers: 2,
        mode: ProjectMode.hold,
      ).toSettings(),
    );
    Map<String, Object?> run = runFor('held');
    Future<int> worker = ProjectWorker(store, run, probe: idle).execute();
    Map<String, Object?> job() =>
        projectObject((run['jobs'] as List<Object?>).single);
    DateTime deadline = DateTime.now().add(const Duration(minutes: 1));
    while (job()['waitReason'] != 'new builds on hold') {
      expect(DateTime.now().isBefore(deadline), isTrue, reason: '$run');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(job()['status'], 'queued');
    store.cancelFile('held').writeAsStringSync('cancel');
    await worker;
    expect(job()['status'], 'cancelled');
  }, skip: Platform.isWindows);

  test('skipping tests adds an init script and marks the result', () async {
    ProjectDeployment deployment = ProjectDeployment(store);
    Directory export = Directory(p.join(fixture.path, 'export'));
    await deployment.configure(
      'export',
      path: export.path,
      platform: 'plugin',
      auto: true,
    );
    Map<String, Object?> untested = await build(
      'untested',
      options: <String, Object?>{'skipTests': true},
    );
    expect(untested['untested'], isTrue);
    expect(artifactOf(untested)['untested'], isTrue);
    expect(store.retainedRecord('app', 'one')!['untested'], isTrue);
    String log = File(untested['logPath'] as String).readAsStringSync();
    expect(log, contains('test.enabled = false'));
    expect(log, contains('maxParallelForks'));
    expect(log, contains('Delivery to export: succeeded (untested)'));
    Map<String, Object?> delivery = projectObject(
      (untested['deliveries'] as List<Object?>).single,
    );
    expect(delivery['untested'], isTrue);
    expect(
      projectObject((delivery['actions'] as List<Object?>).single)['untested'],
      isTrue,
    );
    Map<String, Object?> manifest() => projectObject(
      (projectReadJson(
                export.listSync().whereType<File>().singleWhere(
                  (File file) => file.path.endsWith('.json'),
                ),
              )['artifacts']
              as List<Object?>)
          .single,
    );
    expect(manifest()['untested'], isTrue);

    Map<String, Object?> tested = await build('tested');
    expect(tested['reusedFrom'], isNull);
    expect(tested['untested'], isNull);
    expect(artifactOf(tested)['untested'], isNull);
    expect(tested['fingerprint'], isNot(untested['fingerprint']));
    expect(
      File(tested['logPath'] as String).readAsStringSync(),
      isNot(contains('test.enabled = false')),
    );
    expect(
      projectObject((tested['deliveries'] as List<Object?>).single)['untested'],
      isNull,
    );
    expect(manifest()['untested'], isNull);
    expect(builds(), 2);
  }, skip: Platform.isWindows);

  test('an untested build only stands in for another untested one', () async {
    Map<String, Object?> skip = <String, Object?>{'skipTests': true};
    await build('untested', options: skip);
    Map<String, Object?> again = await build('again', options: skip);
    expect(again['reusedFrom'], 'untested');
    expect(again['untested'], isTrue);
    expect(builds(), 1);
    Map<String, Object?> trusted = await build(
      'trusted',
      options: <String, Object?>{'changed': true},
    );
    expect(trusted['reusedFrom'], isNull);
    expect(builds(), 2);
    Map<String, Object?> tested = await build('tested-again', options: skip);
    expect(tested['reusedFrom'], 'trusted');
    expect(tested['untested'], isNull);
    expect(builds(), 2);
  }, skip: Platform.isWindows);
}

Map<String, String> projectGitTestEnvironment() =>
    <String, String>{...Platform.environment}..remove('GIT_CONFIG_COUNT');
