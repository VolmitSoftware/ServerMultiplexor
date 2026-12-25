import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// The same for the same sources, whichever system they are compiled on and
/// whichever line ends Git gave them there.
String sourceBuildId(String sourceDirectory) {
  final List<File> files = <File>[
    for (final String folder in const <String>['bin', 'lib'])
      ...Directory(p.join(sourceDirectory, folder))
          .listSync(recursive: true, followLinks: false)
          .whereType<File>()
          .where((File file) => file.path.endsWith('.dart')),
    File(p.join(sourceDirectory, 'pubspec.lock')),
  ];
  final Map<String, File> named = <String, File>{
    for (final File file in files)
      p.split(p.relative(file.path, from: sourceDirectory)).join('/'): file,
  };
  late final Digest digest;
  final ByteConversionSink hash = sha256.startChunkedConversion(
    ChunkedConversionSink<Digest>.withCallback(
      (List<Digest> digests) => digest = digests.single,
    ),
  );
  for (final String name in named.keys.toList()..sort()) {
    hash
      ..add(utf8.encode('$name\n'))
      ..add(
        sha256.convert(<int>[
          for (final int byte in named[name]!.readAsBytesSync())
            if (byte != 0x0d) byte,
        ]).bytes,
      );
  }
  hash.close();
  return '$digest'.substring(0, 16);
}
