@Tags(<String>['project-cli'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/projects/project_build_service.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_model.dart';
import 'package:multiplexor/services/projects/project_store.dart';
import 'package:multiplexor/services/projects/project_worker.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Map<String, Object?> _record(String status, {String? log}) => <String, Object?>{
  'schema': 1,
  'id': 'doomed',
  'createdAt': DateTime.now().toUtc().toIso8601String(),
  'status': status,
  'projects': <Object?>['unreadable'],
  'targets': <String>['missing:plugin'],
  'jobsLimit': 1,
  'memoryMiB': 512,
  'workers': 1,
  'jobs': <Object?>[
    <String, Object?>{
      'key': 'missing:plugin',
      'project': 'missing',
      'target': 'plugin',
      'status': status,
      'logPath': ?log,
      'artifacts': <Object?>[],
    },
  ],
};

/// Deletes the run record while its worker cleans up, as `projects kill` does.
class _KilledDuringCleanup extends ProjectStore {
  _KilledDuringCleanup(super.rootDirectory);

  bool _killed = false;

  @override
  void discard(FileSystemEntity entry) {
    if (!_killed) runFile('doomed').parent.deleteSync(recursive: true);
    _killed = true;
    super.discard(entry);
  }
}

void main() {
  group('a killed run stays gone', () {
    late Directory fixture;
    setUp(
      () => fixture = Directory(
        Directory.systemTemp
            .createTempSync('multiplexor-kill-')
            .resolveSymbolicLinksSync(),
      ),
    );
    tearDown(() {
      final Directory work = ProjectStore(fixture.path).workDirectory;
      if (work.existsSync()) work.deleteSync(recursive: true);
      fixture.deleteSync(recursive: true);
    });

    test('when its worker had not saved it yet', () async {
      final ProjectStore store = _KilledDuringCleanup(fixture.path);
      final File runFile = store.runFile('doomed');
      projectAtomicJson(runFile, _record('queued'));
      expect(await ProjectWorker(store, projectReadJson(runFile)).execute(), 1);
      expect(runFile.existsSync(), isFalse);
    });

    test('while a new worker settles abandoned runs', () async {
      final ProjectStore store = ProjectStore(fixture.path);
      final File runFile = store.runFile('doomed');
      projectAtomicJson(
        runFile,
        _record('running', log: p.join(fixture.path, 'target.log')),
      );
      final Future<void> recovery = store.recoverAbandonedRuns();
      runFile.parent.deleteSync(recursive: true);
      await recovery;
      expect(runFile.existsSync(), isFalse);
    });
  });

  test(
    'kill stops the worker and its build at once and trashes the run',
    () async {
      Directory fixture = Directory(
        Directory.systemTemp
            .createTempSync('multiplexor-kill-')
            .resolveSymbolicLinksSync(),
      );
      Directory source = Directory(p.join(fixture.path, 'sources', 'sample'))
        ..createSync(recursive: true);
      File wrapper = File(p.join(source.path, 'gradlew'))
        ..writeAsStringSync(r'''#!/bin/sh
printf 'gradle-root=%s\n' "$$"
sleep 120 &
printf 'gradle-child=%s\n' "$!"
printf '> Task :hold\n'
wait
''');
      expect(
        Process.runSync('chmod', <String>['755', wrapper.path]).exitCode,
        0,
      );
      ProjectBuildService service = ProjectBuildService(
        rootDirectory: p.join(fixture.path, 'workspace'),
      );
      File runFile = service.store.runFile('doomed');
      projectAtomicJson(runFile, <String, Object?>{
        'schema': 1,
        'id': 'doomed',
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'status': 'queued',
        'projects': <Object?>[
          <String, Object?>{
            'schema': 1,
            'id': 'sample',
            'name': 'Sample',
            'sourceDependencies': <String>[],
            'sourceRoot': p.dirname(source.path),
            'relativePath': 'sample',
            'targets': <Object?>[
              <String, Object?>{
                'id': 'plugin',
                'tasks': <String>['hold'],
                'java': 25,
                'artifacts': <Object?>[],
              },
            ],
          },
        ],
        'targets': <String>['sample:plugin'],
        'jobsLimit': 1,
        'memoryMiB': 512,
        'workers': 1,
        'jobs': <Object?>[
          <String, Object?>{
            'key': 'sample:plugin',
            'project': 'sample',
            'target': 'plugin',
            'status': 'queued',
            'artifacts': <Object?>[],
          },
        ],
      });
      Process? worker;
      Process? unrelated;
      File? log;
      List<int> buildPids = <int>[];
      StringBuffer workerOutput = StringBuffer();
      int? workerExitCode;
      try {
        unrelated = await Process.start('/bin/sleep', <String>['120']);
        worker = await Process.start(
          Platform.resolvedExecutable,
          <String>[
            p.absolute('test', 'support', 'project_worker_main.dart'),
            service.store.workspace,
            'doomed',
          ],
          environment: <String, String>{...Platform.environment}
            ..remove('GIT_CONFIG_COUNT'),
          includeParentEnvironment: false,
        );
        unawaited(
          worker.stdout.transform(utf8.decoder).forEach(workerOutput.write),
        );
        unawaited(
          worker.stderr.transform(utf8.decoder).forEach(workerOutput.write),
        );
        unawaited(worker.exitCode.then((int code) => workerExitCode = code));
        await _waitFor(
          () {
            if (workerExitCode != null) {
              fail('Worker exited $workerExitCode: $workerOutput');
            }
            Map<String, Object?> state = projectReadJson(runFile);
            if (state['status'] == 'failed') {
              fail('Worker failed: ${state['error']}\n$workerOutput');
            }
            Map<String, Object?> job = projectObject(
              (state['jobs'] as List<Object?>).single,
            );
            String? path = job['logPath'] as String?;
            if (path == null) {
              return false;
            }
            log = File(path);
            File ownership = File('$path.process.json');
            if (!log!.existsSync() || !ownership.existsSync()) {
              return false;
            }
            buildPids = RegExp(r'gradle-(?:root|child)=(\d+)')
                .allMatches(log!.readAsStringSync())
                .map((RegExpMatch match) => int.parse(match.group(1)!))
                .toList();
            Map<String, Object?> recorded = projectReadJson(ownership);
            Map<String, Object?> identities = projectObject(
              recorded['identities'],
            );
            return buildPids.length == 2 &&
                identities.containsKey('${buildPids.first}') &&
                recorded['group'] is int;
          },
          reason: () =>
              'Worker did not record the running build: $workerOutput\n${runFile.readAsStringSync()}\n${log?.readAsStringSync()}',
        );
        Directory work = service.store.runWork('doomed');
        expect(work.existsSync(), isTrue);
        List<String> output = <String>[];
        List<String> errors = <String>[];
        Stopwatch elapsed = Stopwatch()..start();
        expect(
          await service.command(
            <String>['kill', 'doomed'],
            output: output.add,
            error: errors.add,
          ),
          0,
          reason: errors.join('\n'),
        );
        // The build itself would hold on for two minutes.
        expect(elapsed.elapsed, lessThan(const Duration(seconds: 30)));
        expect(output.single, contains('doomed'));
        expect(
          await worker.exitCode.timeout(const Duration(seconds: 30)),
          isNot(0),
        );
        for (int id in buildPids) {
          expect(
            await _running(id),
            isFalse,
            reason: 'Killed build $id is still running',
          );
        }
        expect(await _running(unrelated.pid), isTrue);
        expect(runFile.parent.existsSync(), isFalse);
        expect(work.existsSync(), isFalse);
        expect(service.store.workerFile.existsSync(), isFalse);
        expect(service.status()['runs'], isEmpty);
        expect(
          await service.command(
            <String>['kill', 'doomed'],
            output: (_) {},
            error: errors.add,
          ),
          isNot(0),
        );
      } finally {
        worker?.kill(ProcessSignal.sigkill);
        if (worker != null) {
          await worker.exitCode;
        }
        for (int id in buildPids) {
          if (await _running(id)) {
            Process.killPid(id, ProcessSignal.sigkill);
          }
        }
        unrelated?.kill(ProcessSignal.sigkill);
        if (unrelated != null) {
          await unrelated.exitCode;
        }
        if (service.store.workDirectory.existsSync()) {
          service.store.workDirectory.deleteSync(recursive: true);
        }
        fixture.deleteSync(recursive: true);
      }
    },
    skip: Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

Future<void> _waitFor(
  bool Function() ready, {
  required String Function() reason,
}) async {
  // Dart compiles the worker first, which can take over a minute under load.
  DateTime deadline = DateTime.now().add(const Duration(minutes: 3));
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) {
      fail(reason());
    }
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

Future<bool> _running(int id) async {
  ProcessResult result = await Process.run('ps', <String>[
    '-p',
    '$id',
    '-o',
    'stat=',
  ]);
  return result.exitCode == 0 && !'${result.stdout}'.trim().startsWith('Z');
}
