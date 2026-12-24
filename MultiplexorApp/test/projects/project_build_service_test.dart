import 'dart:io';

import 'package:multiplexor/services/projects/project_build_service.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_model.dart';
import 'package:multiplexor/services/projects/project_store.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

// The worker these requests start is the bare Dart VM, which exits at once.
void main() {
  late Directory fixture;
  late ProjectBuildService service;
  late ProjectStore store;

  setUp(() {
    fixture = Directory(
      Directory.systemTemp
          .createTempSync('multiplexor-build-service-')
          .resolveSymbolicLinksSync(),
    );
    Directory(
      p.join(fixture.path, 'sources', 'alpha'),
    ).createSync(recursive: true);
    service = ProjectBuildService(
      rootDirectory: p.join(fixture.path, 'workspace'),
    );
    store = service.store;
    projectAtomicJson(store.catalogFile, <String, Object?>{
      'schema': 1,
      'projects': <Object?>[
        <String, Object?>{
          'schema': 1,
          'id': 'alpha',
          'name': 'Alpha',
          'sourceDependencies': <String>[],
          'sourceRoot': p.join(fixture.path, 'sources'),
          'relativePath': 'alpha',
          'targets': <Object?>[
            <String, Object?>{
              'id': 'plugin',
              'tasks': <String>['build'],
              'memoryMiB': 512,
              'workers': 1,
              'artifacts': <Object?>[],
            },
          ],
        },
      ],
    });
  });

  tearDown(() {
    if (store.workDirectory.existsSync()) {
      store.workDirectory.deleteSync(recursive: true);
    }
    fixture.deleteSync(recursive: true);
  });

  Map<String, Object?> request(String id) => projectReadJson(store.runFile(id));

  test('a build tests and may reuse unless asked otherwise', () async {
    Map<String, Object?> plain = request(
      await service.build(<String>['alpha']),
    );
    expect(plain['status'], 'queued');
    expect(plain['targets'], <String>['alpha:plugin']);
    expect(plain['skipTests'], isFalse);
    expect(plain['rebuild'], isFalse);
    expect(plain['changed'], isFalse);
    Map<String, Object?> quick = request(
      await service.build(<String>['--all'], skipTests: true, rebuild: true),
    );
    expect(quick['skipTests'], isTrue);
    expect(quick['rebuild'], isTrue);
  });

  test('the command line takes the same options', () async {
    List<String> output = <String>[];
    expect(
      await service.command(
        <String>['build', 'alpha', '--skip-tests', '--changed', '--json'],
        output: output.add,
        error: fail,
      ),
      0,
    );
    Map<String, Object?> run = store.runs().single;
    expect(output.single, contains(run['id'] as String));
    expect(run['skipTests'], isTrue);
    expect(run['changed'], isTrue);

    List<String> errors = <String>[];
    expect(
      await service.command(
        <String>['build', 'alpha', '--changed', '--rebuild'],
        output: output.add,
        error: errors.add,
      ),
      2,
    );
    expect(errors.single, 'Choose --changed or --rebuild');
    expect(store.runs(), hasLength(1));
  });

  test('retrying an untested run stays untested', () async {
    for (bool skipTests in <bool>[true, false]) {
      String id = await service.build(<String>['alpha'], skipTests: skipTests);
      Map<String, Object?> run = request(id);
      run['status'] = 'failed';
      projectObject((run['jobs'] as List<Object?>).single)['status'] = 'failed';
      projectAtomicJson(store.runFile(id), run);
      expect(
        await service.command(
          <String>['retry', id],
          output: (_) {},
          error: fail,
        ),
        0,
      );
      Map<String, Object?> retry = store.runs().singleWhere(
        (Map<String, Object?> run) => run['retryOf'] == id,
      );
      expect(retry['skipTests'], skipTests);
      expect(retry['changed'], isTrue);
    }
  });
}
