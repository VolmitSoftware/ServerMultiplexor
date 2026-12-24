import 'dart:convert';
import 'dart:io';

/// Every line of the build log at [path], oldest first. Never throws: a log
/// that cannot be read says so in its place.
Future<List<String>> readProjectLog(String path) async {
  try {
    final String text = utf8.decode(
      await File(path).readAsBytes(),
      allowMalformed: true,
    );
    return const LineSplitter().convert(text);
  } on FileSystemException catch (error) {
    return <String>['Log unavailable: ${error.osError?.message ?? path}'];
  }
}
