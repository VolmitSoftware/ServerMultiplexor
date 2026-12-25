import 'dart:io';

import 'package:multiplexor/utils/source_build_id.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  String idOf(Map<String, String> files) {
    final Directory root = Directory.systemTemp.createTempSync('mx-build-id-');
    addTearDown(() => root.deleteSync(recursive: true));
    for (final MapEntry<String, String> file in files.entries) {
      File(p.join(root.path, file.key))
        ..createSync(recursive: true)
        ..writeAsStringSync(file.value);
    }
    return sourceBuildId(root.path);
  }

  const Map<String, String> sources = <String, String>{
    'bin/main.dart': 'void main() {\n  print(1);\n}\n',
    'lib/a.dart': 'int a = 1;\n',
    'pubspec.lock': 'packages:\n  a: 1\n',
  };

  test('a checkout with Windows line ends is the same build', () {
    expect(
      idOf(<String, String>{
        for (final MapEntry<String, String> file in sources.entries)
          file.key: file.value.replaceAll('\n', '\r\n'),
      }),
      idOf(sources),
    );
  });

  test('changed code is another build', () {
    expect(
      idOf(<String, String>{...sources, 'lib/a.dart': 'int a = 2;\n'}),
      isNot(idOf(sources)),
    );
  });
}
