import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory scratch;
  late File fixture;

  setUpAll(() async {
    scratch = Directory.systemTemp.createTempSync('build-prompts-');
    fixture = File(p.join(scratch.path, 'prompt.dill'));
    ProcessResult result =
        await Process.run(Platform.resolvedExecutable, <String>[
          'compile',
          'kernel',
          'test/support/project_build_prompt.dart',
          '-o',
          fixture.path,
        ]);
    expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
  });

  tearDownAll(() => scratch.deleteSync(recursive: true));

  Future<Map<String, Object?>> run(
    String action,
    List<String> input, {
    List<String> options = const <String>[],
  }) async {
    Process process = await Process.start(Platform.resolvedExecutable, <String>[
      fixture.path,
      action,
      ...options,
    ]);
    Future<String> output = utf8.decoder.bind(process.stdout).join();
    Future<String> errors = utf8.decoder.bind(process.stderr).join();
    process.stdin.writeln(input.join('\n'));
    await process.stdin.close();
    int code = await process.exitCode.timeout(
      const Duration(seconds: 30),
      onTimeout: () {
        process.kill();
        throw StateError('Build prompt did not finish');
      },
    );
    String text = await output;
    expect(code, 0, reason: '$text\n${await errors}');
    int marker = text.lastIndexOf('RESULT=');
    expect(marker, greaterThanOrEqualTo(0));
    return <String, Object?>{
      ...jsonDecode(text.substring(marker + 7)) as Map<String, Object?>,
      'output': text.substring(0, marker),
    };
  }

  Future<List<Object?>?> prompt(
    String action,
    List<String> input, {
    List<String> options = const <String>[],
  }) async =>
      (await run(action, input, options: options))['result'] as List<Object?>?;

  test('b builds the checked targets without asking', () async {
    Map<String, Object?> state = await run('build', const <String>[]);
    expect((state['result'] as List<Object?>).take(3), <String>[
      'build',
      '--targets',
      'wormholes:bukkit,wormholes:fabric',
    ]);
    expect(state['output'], isEmpty);
  });

  test('b builds the focused target when nothing is checked', () async {
    expect(
      await prompt(
        'build',
        const <String>[],
        options: <String>['unchecked', 'auto'],
      ),
      <String>[
        'build',
        'wormholes',
        '--packaging',
        'compact',
        '--target',
        'bukkit',
      ],
    );
  });

  test('b on a project builds what its destinations take, else all', () async {
    expect(
      await prompt(
        'build',
        const <String>[],
        options: <String>['project', 'auto'],
      ),
      <String>['build', 'wormholes', '--packaging', 'compact', '--all-targets'],
    );
    expect(
      (await prompt(
        'build',
        const <String>[],
        options: <String>['project', 'destinations'],
      ))!.take(3),
      <String>['build', '--targets', 'wormholes:bukkit'],
    );
  });

  test('b on a workspace without projects says how to add one', () async {
    expect(
      await prompt('build', const <String>[], options: <String>['empty']),
      <String>['notice', 'No projects. Press i to convert or s to scan.'],
    );
  });

  test('a full log opens only for a target that has one', () async {
    expect(
      await prompt('logs', const <String>[], options: <String>['logged']),
      <String>['log'],
    );
    expect(await prompt('logs', const <String>[]), <String>[
      'notice',
      'Wormholes bukkit has no build log.',
    ]);
    expect(
      await prompt('logs', const <String>[], options: <String>['project']),
      <String>['notice', 'Select a target to see its log.'],
    );
  });

  test(
    'checked targets default to running Gradle and compact packaging',
    () async {
      expect(await prompt('buildMenu', <String>['1']), <String>[
        'build',
        '--targets',
        'wormholes:bukkit,wormholes:fabric',
        '--packaging',
        'compact',
        '--jobs',
        '3',
        '--memory',
        '16384',
        '--workers',
        '6',
      ]);
    },
  );

  test('automatic dashboard builds inherit the allocator', () async {
    expect(await prompt('buildMenu', ['1'], options: ['auto']), [
      'build',
      '--targets',
      'wormholes:bukkit,wormholes:fabric',
      '--packaging',
      'compact',
    ]);
    expect(await prompt('limits', ['a']), ['limits', '--auto']);
  });

  test('automatic limits show no numbers until one is entered', () async {
    String output =
        (await run(
              'limits',
              <String>['q'],
              options: <String>['auto'],
            ))['output']
            as String;
    expect('automatic'.allMatches(output), hasLength(3));

    Map<String, Object?> edited = await run(
      'limits',
      <String>['1', '7', '4'],
      options: <String>['auto'],
    );
    output = edited['output'] as String;
    expect(output, matches(RegExp(r'Parallel builds\s+\(7\)')));
    expect((edited['result']! as List<Object?>).take(3), <String>[
      'limits',
      '--jobs',
      '7',
    ]);
  });

  test('governor controls preserve the current limits', () async {
    expect(await prompt('limits', ['w']), ['limits', '--mode', 'quiet']);
    expect(await prompt('limits', ['h']), ['limits', '--mode', 'hold']);
  });

  test('the build switches retain the checked scope', () async {
    expect(await prompt('buildMenu', <String>['5', '6', '7', '1']), <String>[
      'build',
      '--targets',
      'wormholes:bukkit,wormholes:fabric',
      '--changed',
      '--skip-tests',
      '--packaging',
      'local',
      '--jobs',
      '3',
      '--memory',
      '16384',
      '--workers',
      '6',
    ]);
  });

  test('Back from limits returns to the build menu', () async {
    List<Object?>? result = await prompt('buildMenu', <String>['8', '5', '1']);
    expect(result, isNotNull);
    expect(result!.take(3), <String>[
      'build',
      '--targets',
      'wormholes:bukkit,wormholes:fabric',
    ]);
  });

  test('q returns from each Projects menu without dispatching', () async {
    for (String action in <String>['buildMenu', 'limits', 'history']) {
      expect(await prompt(action, <String>['q']), isNull, reason: action);
    }
  });

  test('q returns one level and discards unsaved limits', () async {
    expect(
      await prompt('buildMenu', <String>['8', '1', '7', 'q', '8', '4']),
      <String>['limits', '--jobs', '3', '--memory', '16384', '--workers', '6'],
    );
  });

  test('q remains ordinary text in source folder input', () async {
    expect(await prompt('scan', <String>['q']), <String>['scan', 'q']);
  });

  test('Back from build dispatches nothing', () async {
    expect(await prompt('buildMenu', <String>['9']), isNull);
  });

  test('my destinations are the default build scope for checks', () async {
    expect(
      await prompt(
        'buildMenu',
        <String>['1'],
        options: <String>['destinations'],
      ),
      <String>[
        'build',
        '--targets',
        'wormholes:bukkit',
        '--packaging',
        'compact',
        '--jobs',
        '3',
        '--memory',
        '16384',
        '--workers',
        '6',
      ],
    );
  });

  test('a project builds for my destinations on Enter', () async {
    List<Object?>? result = await prompt(
      'buildMenu',
      <String>[''],
      options: <String>['destinations', 'project'],
    );
    expect(result!.take(3), <String>['build', '--targets', 'wormholes:bukkit']);
  });

  test(
    'every target and everything for my destinations stay offered',
    () async {
      expect(
        (await prompt(
          'buildMenu',
          <String>['3'],
          options: <String>['destinations', 'project'],
        ))!.take(3),
        <String>['build', '--targets', 'wormholes:bukkit,react:bukkit'],
      );
      expect(
        (await prompt(
          'buildMenu',
          <String>['2'],
          options: <String>['destinations', 'project'],
        ))!.take(3),
        <String>['build', 'wormholes', '--packaging'],
      );
    },
  );

  test('build switches persist in the shared options', () async {
    Map<String, Object?> state = await run('buildMenu', <String>[
      '5',
      '7',
      'q',
    ]);
    expect(state['result'], isNull);
    expect(state['options'], <String, Object?>{
      'reuseUnchanged': true,
      'packaging': 'local',
    });
  });

  test('rebuilding the failed rows of one run uses the engine retry', () async {
    expect(
      await prompt('retry', <String>[], options: <String>['failed-latest']),
      <String>['retry', 'run-two'],
    );
  });

  test('a retry never rebuilds targets a newer run fixed', () async {
    List<Object?>? result = await prompt(
      'retry',
      <String>[],
      options: <String>['failed-one-run'],
    );
    expect(result!.take(4), <String>[
      'build',
      '--targets',
      'wormholes:fabric',
      '--packaging',
    ]);
  });

  test('failed rows from several runs rebuild their targets', () async {
    expect(
      await prompt('retry', <String>[], options: <String>['failed-two-runs']),
      <String>[
        'build',
        '--targets',
        'wormholes:bukkit,wormholes:fabric',
        '--packaging',
        'compact',
        '--jobs',
        '3',
        '--memory',
        '16384',
        '--workers',
        '6',
      ],
    );
  });

  test('history lists runs by what they built, not their IDs', () async {
    Map<String, Object?> state = await run('history', <String>['2']);
    expect(state['result'], <String>['view', 'run-one']);
    expect(state['output'], contains('wormholes, react - 2 failed, 1 built'));
    expect(state['output'], isNot(contains('run-one')));
  });

  test('target counts read naturally', () async {
    Map<String, Object?> state = await run('buildMenu', <String>['q']);
    expect(state['output'], contains('Wormholes, all 2 targets'));
    expect(state['output'], contains('Everything, all 3 targets'));
  });

  test('filtered build scopes say how many targets they take', () async {
    Map<String, Object?> state = await run(
      'buildMenu',
      <String>['q'],
      options: <String>['destinations', 'project'],
    );
    expect(
      state['output'],
      contains('Every target my destinations take (2 of 3)'),
    );
    expect(
      state['output'],
      contains('Wormholes, targets my destinations take (1 of 2)'),
    );
    expect(state['output'], contains('Reuse unchanged builds  (Off)'));
    expect(state['output'], contains('Run tests  (On)'));
  });
}
