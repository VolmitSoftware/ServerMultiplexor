import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

late Directory _scratch;
late File _fixture;

void main() {
  setUpAll(() async {
    _scratch = Directory.systemTemp.createTempSync('destination-prompts-');
    _fixture = File(p.join(_scratch.path, 'prompt.dill'));
    ProcessResult result =
        await Process.run(Platform.resolvedExecutable, <String>[
          'compile',
          'kernel',
          'test/support/project_destination_prompt.dart',
          '-o',
          _fixture.path,
        ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  });

  tearDownAll(() {
    if (_scratch.existsSync()) _scratch.deleteSync(recursive: true);
  });

  test('delivery previews inline and asks once, defaulting to yes', () async {
    List<String> preview = <String>[
      'deploy',
      '--to',
      'exports',
      '--targets',
      'wormholes:bukkit',
      '--preview',
      '--json',
    ];
    _PromptResult declined = await _prompt('deploy', <String>['1', 'n']);
    expect(declined.data['calls'], <List<String>>[preview]);
    expect(declined.data['result'], isNull);
    _PromptResult confirmed = await _prompt('deploy', <String>['1', '']);
    expect(confirmed.data['result'], <String>[
      'deploy',
      '--to',
      'exports',
      '--targets',
      'wormholes:bukkit',
    ]);
    expect(confirmed.data['calls'], declined.data['calls']);
    expect(confirmed.output, contains('install  wormholes.jar'));
    expect(confirmed.output, contains('Deliver 1 jar to exports?'));
    expect(confirmed.output, isNot(contains('Deliver only')));
  });

  test('kept jars deliver after a newer run was cancelled', () async {
    _PromptResult result = await _prompt(
      'deploy',
      <String>['1', ''],
      options: <String>['kept'],
    );
    expect(result.data['result'], <String>[
      'deploy',
      '--to',
      'exports',
      '--targets',
      'wormholes:bukkit',
    ]);
  });

  test('a history run delivers its own jars', () async {
    _PromptResult result = await _prompt(
      'deploy',
      <String>['1', 'y'],
      options: <String>['pinned'],
    );
    expect(result.data['result'], <String>[
      'deploy',
      'run-one',
      '--to',
      'exports',
      '--targets',
      'wormholes:bukkit',
    ]);
  });

  test('delivery Back and Escape leave destinations unchanged', () async {
    for (String key in <String>['q', 'esc', '3']) {
      _PromptResult result = await _prompt('deploy', <String>[key]);
      expect(result.data['result'], isNull);
      expect(result.data['calls'], isEmpty);
    }
  });

  test('a failed preview explains itself without asking', () async {
    _PromptResult result = await _prompt(
      'deploy',
      <String>['1'],
      options: <String>['failed-preview'],
    );
    expect(result.data['calls'], hasLength(1));
    expect(result.data['result'], <String>[
      'notice',
      'Cannot deliver to exports: Instance must be stopped and unlocked: demo',
    ]);
    expect(result.output, isNot(contains('jar to exports?')));
  });

  test('empty delivery selection can return without changes', () async {
    _PromptResult result = await _prompt(
      'deploy',
      <String>['2'],
      options: <String>['empty'],
    );
    expect(result.data['result'], isNull);
    expect(result.data['calls'], isEmpty);
  });

  test('nothing built says so instead of opening a menu', () async {
    _PromptResult result = await _prompt(
      'deploy',
      <String>[],
      options: <String>['unbuilt'],
    );
    expect(result.data['result'], <String>[
      'notice',
      'Nothing built to deliver for Wormholes bukkit. Build it with b first.',
    ]);
    expect(result.data['calls'], isEmpty);
  });
}

Future<_PromptResult> _prompt(
  String action,
  List<String> input, {
  List<String> options = const <String>[],
}) async {
  Map<String, String> environment = Map<String, String>.from(
    Platform.environment,
  )..remove('GIT_CONFIG_COUNT');
  Process process = await Process.start(
    Platform.resolvedExecutable,
    <String>[_fixture.path, action, ...options],
    environment: environment,
    includeParentEnvironment: false,
  );
  Future<String> output = utf8.decoder.bind(process.stdout).join();
  Future<String> errors = utf8.decoder.bind(process.stderr).join();
  process.stdin.writeln(input.join('\n'));
  await process.stdin.close();
  int code = await process.exitCode.timeout(
    const Duration(seconds: 30),
    onTimeout: () {
      process.kill();
      throw StateError('Destination prompt did not finish');
    },
  );
  String result = await output;
  expect(code, 0, reason: '$result\n${await errors}');
  int marker = result.lastIndexOf('RESULT=');
  expect(marker, greaterThanOrEqualTo(0));
  return _PromptResult(
    result,
    Map<String, Object?>.from(
      jsonDecode(result.substring(marker + 7)) as Map<String, Object?>,
    ),
  );
}

class _PromptResult {
  const _PromptResult(this.output, this.data);

  final String output;
  final Map<String, Object?> data;
}
