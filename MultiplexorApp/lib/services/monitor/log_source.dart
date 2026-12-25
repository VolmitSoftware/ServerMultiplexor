import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// A growing log on this computer or on another machine.
abstract interface class LogSource {
  /// How many bytes [OpenLog.head] holds, to notice a replaced log.
  static const int headBytes = 64;

  /// Throws [FileSystemException] when there is no log, and [LogUnreachable]
  /// when nobody can tell.
  Future<OpenLog> open();
}

abstract interface class OpenLog {
  int get length;
  Uint8List get head;

  Future<Uint8List> read(int from, int count);

  Future<void> close();
}

final class LogUnreachable implements Exception {
  const LogUnreachable();
}

final class FileLog implements LogSource {
  const FileLog(this.path);

  final String path;

  @override
  Future<OpenLog> open() async {
    final RandomAccessFile file = await File(path).open();
    try {
      final int length = await file.length();
      return _OpenFile(
        file,
        length,
        await file.read(math.min(LogSource.headBytes, length)),
      );
    } catch (_) {
      await file.close();
      rethrow;
    }
  }
}

final class _OpenFile implements OpenLog {
  _OpenFile(this._file, this.length, this.head);

  final RandomAccessFile _file;

  @override
  final int length;

  @override
  final Uint8List head;

  @override
  Future<Uint8List> read(int from, int count) async {
    await _file.setPosition(from);
    return _file.read(count);
  }

  @override
  Future<void> close() async {
    try {
      await _file.close();
    } on FileSystemException {
      // The read already succeeded or failed on its own terms.
    }
  }
}
