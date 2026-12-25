import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../utils/async_work_pool.dart';

/// Files another Multiplexor sent here for one of its commands to read.
final class MachineUploads {
  MachineUploads(String stateDirectory)
    : directory = Directory(p.join(stateDirectory, 'machine-uploads'));

  final Directory directory;
  final Map<String, _Upload> _open = <String, _Upload>{};

  static const Duration kept = Duration(days: 1);

  /// Deletes what earlier connections left behind.
  void prune({DateTime? now}) {
    if (!directory.existsSync()) return;
    final DateTime limit = (now ?? DateTime.now()).subtract(kept);
    for (final FileSystemEntity entry in directory.listSync(
      followLinks: false,
    )) {
      try {
        if (entry.statSync().modified.isBefore(limit)) {
          entry.deleteSync(recursive: true);
        }
      } on FileSystemException {
        // Something still reads it. The next connection tries again.
      }
    }
  }

  Future<String> open(String name, int size) async {
    if (name.isEmpty ||
        name.length > 200 ||
        name == '.' ||
        name == '..' ||
        RegExp(r'[\x00-\x1f\x7f/\\:*?"<>|]').hasMatch(name)) {
      throw FormatException('This file name cannot be sent: $name');
    }
    if (size < 0) throw const FormatException('Invalid upload size');
    final String token = _token();
    final Directory folder = Directory(p.join(directory.path, token));
    await folder.create(recursive: true);
    final File file = File(p.join(folder.path, name));
    _open[token] = _Upload(file, await file.open(mode: FileMode.write), size);
    return token;
  }

  Future<void> write(String token, int offset, Uint8List bytes) {
    final _Upload upload = _require(token);
    return upload.gate.run(() async {
      if (offset < 0 || offset + bytes.length > upload.size) {
        throw const FormatException('Upload outside its announced size');
      }
      await upload.handle.setPosition(offset);
      await upload.handle.writeFrom(bytes);
    });
  }

  /// Ends an upload and returns the path of the verified file.
  Future<String> close(String token, String sha256Hex) async {
    final _Upload upload = _require(token);
    _open.remove(token);
    await upload.gate.run(upload.handle.close);
    final Digest digest = await sha256.bind(upload.file.openRead()).first;
    if (await upload.file.length() != upload.size || '$digest' != sha256Hex) {
      await upload.file.parent.delete(recursive: true);
      throw StateError('${p.basename(upload.file.path)} arrived damaged');
    }
    return upload.file.path;
  }

  /// Drops uploads a lost connection never finished.
  Future<void> abandon() async {
    for (final _Upload upload in _open.values.toList()) {
      await upload.gate.run(upload.handle.close);
      await upload.file.parent.delete(recursive: true);
    }
    _open.clear();
  }

  _Upload _require(String token) =>
      _open[token] ?? (throw const FormatException('Unknown upload'));

  static String _token() {
    final Random random = Random.secure();
    return List<String>.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}

final class _Upload {
  _Upload(this.file, this.handle, this.size);

  final File file;
  final RandomAccessFile handle;
  final int size;
  final AsyncGate gate = AsyncGate();
}
