import 'dart:io';

/// Windows keeps a folder while a process or a read that just ended uses it.
Future<void> deleteFolder(Directory folder) async {
  final Stopwatch waited = Stopwatch()..start();
  while (folder.existsSync()) {
    try {
      folder.deleteSync(recursive: true);
    } on FileSystemException {
      if (waited.elapsed > const Duration(seconds: 10)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }
}
