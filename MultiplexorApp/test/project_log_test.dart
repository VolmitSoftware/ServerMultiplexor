import 'dart:io';

import 'package:multiplexor/services/projects/project_log.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory scratch;
  setUp(() => scratch = Directory.systemTemp.createTempSync('project-log-'));
  tearDown(() => scratch.deleteSync(recursive: true));

  test('reads every line, past the tail the pane shows', () async {
    final File log = File(p.join(scratch.path, 'build.log'))
      ..writeAsStringSync(
        List<String>.generate(20000, (int index) => 'line $index').join('\r\n'),
      );
    final List<String> lines = await readProjectLog(log.path);
    expect(lines, hasLength(20000));
    expect(lines.first, 'line 0');
    expect(lines.last, 'line 19999');
  });

  test('keeps the readable part of a log cut inside a character', () async {
    final File log = File(p.join(scratch.path, 'build.log'))
      ..writeAsBytesSync(<int>[...'ok\n'.codeUnits, 0xe2, 0x94]);
    expect(await readProjectLog(log.path), hasLength(2));
  });

  test('a missing log says so', () async {
    final List<String> lines = await readProjectLog(
      p.join(scratch.path, 'gone.log'),
    );
    expect(lines.single, startsWith('Log unavailable: '));
  });
}
