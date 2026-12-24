import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../utils/delete_path.dart';

/// Recovery trees contain regular files and directories only. External links
/// are captured by value so cache pruning and shared-data edits cannot alter a
/// saved recovery point. Whole servers take a while to copy and hash, so that
/// work runs in its own isolate and the dashboard keeps drawing.
class RecoverySnapshot {
  static const int version = 2;

  static Future<void> copy(
    Directory source,
    Directory destination, {
    bool includeLogs = true,
  }) {
    final String from = source.path;
    final String to = destination.path;
    return Isolate.run(() => _copy(from, to, includeLogs: includeLogs));
  }

  static void _copy(
    String source,
    String destination, {
    required bool includeLogs,
  }) {
    void visit(String from, String to, Set<String> ancestors) {
      final String resolved =
          FileSystemEntity.typeSync(from) == FileSystemEntityType.directory
          ? Directory(from).resolveSymbolicLinksSync()
          : File(from).resolveSymbolicLinksSync();
      final FileSystemEntityType type = FileSystemEntity.typeSync(resolved);
      if (type == FileSystemEntityType.directory) {
        if (ancestors.contains(resolved)) {
          throw FileSystemException(
            'Recovery snapshot contains a link cycle',
            from,
          );
        }
        Directory(to).createSync(recursive: true);
        final Set<String> next = <String>{...ancestors, resolved};
        for (final FileSystemEntity entry in Directory(
          resolved,
        ).listSync(followLinks: false)) {
          if (!includeLogs && p.basename(entry.path) == 'logs') continue;
          visit(entry.path, p.join(to, p.basename(entry.path)), next);
        }
      } else if (type == FileSystemEntityType.file) {
        File(resolved).copySync(to);
      } else {
        throw FileSystemException(
          'Recovery snapshot requires a readable regular file or directory',
          from,
        );
      }
    }

    visit(source, destination, <String>{});
  }

  static String fileHash(File file) {
    late Digest digest;
    final hash = sha256.startChunkedConversion(
      ChunkedConversionSink<Digest>.withCallback(
        (items) => digest = items.single,
      ),
    );
    final input = file.openSync();
    final buffer = Uint8List(256 * 1024);
    try {
      while (true) {
        final count = input.readIntoSync(buffer);
        if (count == 0) break;
        hash.addSlice(buffer, 0, count, false);
      }
      hash.close();
      return digest.toString();
    } finally {
      input.closeSync();
    }
  }

  static Future<List<Map<String, Object>>> entries(Directory root) {
    final String path = root.path;
    return Isolate.run(() => _entries(Directory(path)));
  }

  static List<Map<String, Object>> _entries(Directory root) {
    final List<Map<String, Object>> result = <Map<String, Object>>[];
    for (final FileSystemEntity entry in root.listSync(
      recursive: true,
      followLinks: false,
    )) {
      final String relative = p.relative(entry.path, from: root.path);
      final FileSystemEntityType type = FileSystemEntity.typeSync(
        entry.path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.file) {
        final File file = File(entry.path);
        result.add(<String, Object>{
          'path': relative,
          'type': 'file',
          'size': file.lengthSync(),
          'sha256': fileHash(file),
        });
      } else if (type == FileSystemEntityType.directory) {
        result.add(<String, Object>{'path': relative, 'type': 'directory'});
      } else {
        throw FileSystemException(
          'Recovery snapshot contains a non-regular entry',
          entry.path,
        );
      }
    }
    result.sort(
      (Map<String, Object> a, Map<String, Object> b) =>
          (a['path']! as String).compareTo(b['path']! as String),
    );
    return result;
  }

  static Future<void> verify(Directory root, Object? expected) {
    final String path = root.path;
    return Isolate.run(() => _verify(Directory(path), expected));
  }

  static void _verify(Directory root, Object? expected) {
    if (!root.existsSync() || expected is! List) {
      throw const FormatException('Invalid recovery snapshot manifest');
    }
    final List<Map<String, Object>> normalized = <Map<String, Object>>[];
    final Set<String> paths = <String>{};
    for (final Object? item in expected) {
      if (item is! Map || item['path'] is! String) {
        throw const FormatException('Invalid recovery snapshot entry');
      }
      final String path = item['path'] as String;
      if (path.isEmpty ||
          p.isAbsolute(path) ||
          p.normalize(path) != path ||
          path == '..' ||
          p.split(path).contains('..') ||
          !paths.add(path)) {
        throw const FormatException('Invalid recovery snapshot path');
      }
      if (item['type'] == 'directory') {
        normalized.add(<String, Object>{'path': path, 'type': 'directory'});
      } else if (item['type'] == 'file' &&
          item['size'] is int &&
          item['sha256'] is String &&
          RegExp(r'^[0-9a-f]{64}$').hasMatch(item['sha256'] as String)) {
        normalized.add(<String, Object>{
          'path': path,
          'type': 'file',
          'size': item['size'] as int,
          'sha256': item['sha256'] as String,
        });
      } else {
        throw const FormatException('Invalid recovery snapshot entry');
      }
    }
    normalized.sort(
      (Map<String, Object> a, Map<String, Object> b) =>
          (a['path']! as String).compareTo(b['path']! as String),
    );
    if (jsonEncode(_entries(root)) != jsonEncode(normalized)) {
      throw const FormatException('Recovery snapshot integrity mismatch');
    }
  }

  /// Both directories must be on the same filesystem. The old tree remains
  /// available until installation and post-install bookkeeping succeed.
  static Future<void> replace(
    Directory prepared,
    Directory target, {
    void Function()? afterInstall,
  }) async {
    final Directory previous = Directory('${prepared.path}.previous');
    final bool existed = target.existsSync();
    if (existed) target.renameSync(previous.path);
    bool installed = false;
    try {
      prepared.renameSync(target.path);
      installed = true;
      afterInstall?.call();
    } catch (_) {
      if (installed) await deletePath(target.path);
      if (existed) previous.renameSync(target.path);
      rethrow;
    }
    if (existed) {
      try {
        await deletePath(previous.path);
      } on FileSystemException {
        // The committed target is valid; retaining the previous tree is safe.
      }
    }
  }
}
