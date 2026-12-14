import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_host.dart';
import 'package:multiplexor/services/projects/project_model.dart';
import 'package:multiplexor/services/projects/project_store.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory fixture;
  late ProjectStore store;
  setUp(() {
    fixture = Directory(
      Directory.systemTemp
          .createTempSync('multiplexor-project-store-')
          .resolveSymbolicLinksSync(),
    );
    store = ProjectStore(p.join(fixture.path, 'workspace'));
    store.directory.createSync(recursive: true);
  });
  tearDown(() {
    if (store.workDirectory.existsSync()) {
      store.workDirectory.deleteSync(recursive: true);
    }
    fixture.deleteSync(recursive: true);
  });

  void recordRun(String id, String createdAt, {String status = 'succeeded'}) {
    projectAtomicJson(store.runFile(id), <String, Object?>{
      'schema': 1,
      'id': id,
      'status': status,
      'createdAt': createdAt,
      'jobs': <Object?>[],
    });
    File(p.join(store.runWork(id).path, 'logs', 'app', 'one.log'))
      ..createSync(recursive: true)
      ..writeAsStringSync(id);
  }

  test('an unreadable run is quarantined once and skipped', () {
    recordRun('good', '2026-01-01T00:00:00.000Z');
    File broken = store.runFile('broken')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"id": "broken", ');
    File partial = store.runFile('partial')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"id": "partial"}');
    expect(store.runs().map((Map<String, Object?> run) => run['id']), <String>[
      'good',
    ]);
    expect(broken.existsSync(), isFalse);
    expect(partial.existsSync(), isFalse);
    expect(
      store.quarantineDirectory.listSync().map(
        (FileSystemEntity entry) => p.basename(entry.path),
      ),
      unorderedEquals(<String>['run-broken', 'run-partial']),
    );
    List<String> warnings = store.warningsFile.readAsLinesSync();
    expect(warnings, hasLength(2));
    expect(store.runs(), hasLength(1));
    expect(store.warningsFile.readAsLinesSync(), hasLength(2));
  });

  test('an unreadable catalog is quarantined so a scan can replace it', () {
    store.catalogFile.writeAsStringSync('{"projects": [{"id": 1}]}');
    expect(store.projects(), isEmpty);
    expect(store.catalogFile.existsSync(), isFalse);
    expect(store.quarantineDirectory.listSync(), hasLength(1));
    expect(store.warningsFile.readAsStringSync(), contains('catalog.json'));
  });

  test('pruning keeps the newest 30 runs and every active run', () {
    String at(int index) => DateTime.utc(
      2026,
      1,
      1,
    ).add(Duration(minutes: index)).toIso8601String();
    for (int index = 0; index < 40; index++) {
      recordRun('run-$index', at(index));
    }
    recordRun('run-active', at(-1), status: 'running');
    Directory(
      p.join(store.runWork('run-39').path, 'sandboxes', 'app'),
    ).createSync(recursive: true);
    store.pruneRuns();
    Set<String> kept = store
        .runs()
        .map((Map<String, Object?> run) => run['id'] as String)
        .toSet();
    expect(kept, <String>{
      for (int index = 10; index < 40; index++) 'run-$index',
      'run-active',
    });
    expect(store.runWork('run-9').existsSync(), isFalse);
    expect(store.runFile('run-9').parent.existsSync(), isFalse);
    expect(
      store
          .runWork('run-39')
          .listSync()
          .map((FileSystemEntity entry) => p.basename(entry.path)),
      <String>['logs'],
    );
  });

  test('retained artifacts are replaced by the next success', () async {
    File built = File(p.join(fixture.path, 'build', 'app.jar'))
      ..createSync(recursive: true)
      ..writeAsStringSync('first');
    List<Map<String, Object?>> first = await store.retainArtifacts(
      'app',
      'one',
      runId: 'run-a',
      fingerprint: 'print-a',
      artifacts: <Map<String, Object?>>[
        <String, Object?>{'source': built.path, 'role': 'runtime'},
      ],
    );
    expect(
      store.retainedArtifacts('app', 'one').single.readAsStringSync(),
      'first',
    );
    expect(
      first.single['file'],
      store.retainedArtifacts('app', 'one').single.path,
    );
    expect(first.single['sha256'], await projectFileHash(built));
    expect(first.single.containsKey('source'), isFalse);
    expect(store.retainedRecord('app', 'one')!['runId'], 'run-a');
    File renamed = File(p.join(fixture.path, 'build', 'app-2.jar'))
      ..writeAsStringSync('second');
    await store.retainArtifacts(
      'app',
      'one',
      runId: 'run-b',
      fingerprint: 'print-b',
      artifacts: <Map<String, Object?>>[
        <String, Object?>{'source': renamed.path, 'role': 'runtime'},
      ],
    );
    expect(
      store
          .retainedArtifacts('app', 'one')
          .map((File file) => p.basename(file.path)),
      <String>['app-2.jar'],
    );
    expect(store.retainedRecord('app', 'one')!['fingerprint'], 'print-b');
    expect(store.retainedArtifacts('app', 'two'), isEmpty);
  });

  Map<String, Object?> declaration(String id) => <String, Object?>{
    'schema': 1,
    'id': id,
    'name': id,
    'sourceDependencies': <String>[],
    'sourceInputs': <String>[],
    'targets': <Object?>[
      <String, Object?>{
        'id': 'one',
        'tasks': <String>['build'],
        'artifacts': <Object?>[],
      },
    ],
  };

  void source(String id, File calls) {
    Directory directory = Directory(p.join(fixture.path, 'sources', id))
      ..createSync(recursive: true);
    File(p.join(directory.path, 'gradle', 'multiplexor.gradle'))
      ..createSync(recursive: true)
      ..writeAsStringSync('ext.multiplexor = [:]');
    File(p.join(directory.path, 'build.gradle')).writeAsStringSync('// $id');
    File wrapper = File(p.join(directory.path, 'gradlew'))
      ..writeAsStringSync('''#!/bin/sh
echo 'start $id' >> '${calls.path}'
if [ -f '${calls.path}.parallel' ]; then
  remaining=200
  while [ "\$(grep -c '^start ' '${calls.path}')" -lt 2 ]; do
    remaining=\$((remaining - 1))
    [ "\$remaining" -gt 0 ] || { echo 'Second scan never started' >&2; exit 1; }
    sleep 0.05
  done
fi
echo 'end $id' >> '${calls.path}'
printf '%s\\n' 'MULTIPLEXOR_PROJECT=${jsonEncode(declaration(id))}'
''');
    expect(Process.runSync('chmod', <String>['755', wrapper.path]).exitCode, 0);
  }

  test(
    'scans read changed projects in parallel and skip unchanged ones',
    () async {
      File calls = File(p.join(fixture.path, 'calls.log'));
      source('alpha', calls);
      source('beta', calls);
      // Both wrappers must start before either exits. Give the scheduler a
      // healthy sample even when other tests are using the runner's memory.
      final parallel = File('${calls.path}.parallel')..createSync();
      List<BuildProject> first = await store.scan(
        p.join(fixture.path, 'sources'),
        (_) {},
        concurrency: 2,
        probe: (_) async =>
            const ProjectHostSample(4, 16384, 12288, false, 10, {}),
      );
      parallel.deleteSync();
      expect(first.map((BuildProject project) => project.id), <String>[
        'alpha',
        'beta',
      ]);
      List<String> lines = calls.readAsLinesSync();
      expect(lines, hasLength(4));
      expect(lines.take(2), unorderedEquals(['start alpha', 'start beta']));
      expect(lines.skip(2), unorderedEquals(['end alpha', 'end beta']));
      calls.deleteSync();
      List<String> reports = <String>[];
      List<BuildProject> unchanged = await store.scan(
        p.join(fixture.path, 'sources'),
        reports.add,
        concurrency: 2,
      );
      expect(calls.existsSync(), isFalse);
      expect(unchanged.map((BuildProject project) => project.id), <String>[
        'alpha',
        'beta',
      ]);
      expect(reports, contains('Unchanged alpha'));
      File(
        p.join(fixture.path, 'sources', 'beta', 'build.gradle'),
      ).writeAsStringSync('// edited');
      await store.scan(p.join(fixture.path, 'sources'), (_) {}, concurrency: 2);
      expect(
        calls
            .readAsLinesSync()
            .map((String line) => line.split(' ')[1])
            .toSet(),
        <String>{'beta'},
      );
      expect(
        store.projects().map((BuildProject project) => project.id),
        <String>['alpha', 'beta'],
      );
    },
    skip: Platform.isWindows,
  );

  test('unchanged run and catalog files are not parsed again', () {
    recordRun('one', '2026-01-01T00:00:00.000Z');
    recordRun('two', '2026-01-02T00:00:00.000Z');
    projectAtomicJson(store.catalogFile, <String, Object?>{
      'projects': <Object?>[],
    });
    List<Map<String, Object?>> first = store.runs();
    List<BuildProject> catalog = store.projects();
    expect(store.runs(), same(first));
    expect(store.projects(), same(catalog));
    recordRun('two', '2026-01-02T00:00:00.000Z', status: 'failed');
    List<Map<String, Object?>> second = store.runs();
    expect(second, isNot(same(first)));
    expect(second.last, same(first.last));
    expect(second.first['status'], 'failed');
    store.runFile('one').parent.deleteSync(recursive: true);
    expect(store.runs().map((Map<String, Object?> run) => run['id']), <String>[
      'two',
    ]);
    projectAtomicJson(store.catalogFile, <String, Object?>{
      'projects': <Object?>[],
      'changed': true,
    });
    expect(store.projects(), isNot(same(catalog)));
  });

  test('dashboard preferences round-trip and tolerate damage', () {
    expect(store.dashboardState(), isEmpty);
    store.saveDashboardState(<String, Object?>{
      'checked': <String>['iris:bukkit'],
      'packaging': 'local',
    });
    expect(store.dashboardState(), <String, Object?>{
      'checked': <String>['iris:bukkit'],
      'packaging': 'local',
    });
    store.dashboardFile.writeAsStringSync('{"checked": ');
    expect(store.dashboardState(), isEmpty);
  });
}
