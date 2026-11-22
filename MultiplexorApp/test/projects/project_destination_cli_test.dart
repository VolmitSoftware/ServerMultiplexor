import 'dart:io';

import 'package:multiplexor/services/projects/project_build_service.dart';
import 'package:test/test.dart';

void main() {
  late Directory workspace;
  late ProjectBuildService service;
  setUp(() {
    workspace = Directory(
      Directory.systemTemp
          .createTempSync('multiplexor-destination-')
          .resolveSymbolicLinksSync(),
    );
    service = ProjectBuildService(rootDirectory: workspace.path);
  });
  tearDown(() => workspace.deleteSync(recursive: true));

  Future<(int, List<String>, List<String>)> run(List<String> arguments) async {
    List<String> output = <String>[];
    List<String> errors = <String>[];
    int code = await service.command(
      arguments,
      output: output.add,
      error: errors.add,
    );
    return (code, output, errors);
  }

  test(
    'a remote destination without a connection says how to add one',
    () async {
      (int, List<String>, List<String>) result = await run(<String>[
        'destination',
        'panel',
        '--server',
        'Survival',
        '--platform',
        'plugin',
        '--mc',
        '26.3',
        '--json',
      ]);
      expect(result.$1, 2);
      expect(result.$3.single, contains('./start.sh remote connect'));
      expect(service.destinations(), isEmpty);
    },
  );

  test('auto delivery is switched per destination from the CLI', () async {
    String path = '${workspace.path}/exports';
    expect(
      (await run(<String>[
        'destination',
        'exports',
        '--path',
        path,
        '--auto',
        'off',
      ])).$1,
      0,
    );
    expect(service.destinations().single['auto'], isFalse);
    (int, List<String>, List<String>) bad = await run(<String>[
      'destination',
      'exports',
      '--path',
      path,
      '--auto',
      'maybe',
    ]);
    expect(bad.$1, 2);
    expect(bad.$3.single, '--auto expects on or off, not maybe');
    expect(
      (await run(<String>[
        'destination',
        'exports',
        '--remove',
        '--auto',
        'on',
      ])).$1,
      2,
    );
  });

  test('deploy without a run needs kept jars', () async {
    await run(<String>[
      'destination',
      'exports',
      '--path',
      '${workspace.path}/out',
    ]);
    (int, List<String>, List<String>) result = await run(<String>[
      'deploy',
      '--to',
      'exports',
      '--targets',
      'iris:bukkit',
      '--preview',
    ]);
    expect(result.$1, 1);
    expect(result.$3.single, 'No successful build is kept for iris:bukkit');
  });
}
