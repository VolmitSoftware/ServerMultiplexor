import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../monitor/log_source.dart';
import 'machine_connection.dart';
import 'machine_protocol.dart';
import 'server_id.dart';

/// The log of a server on another machine: its captured terminal with
/// [console], its `latest.log` without.
final class MachineLog implements LogSource {
  const MachineLog(this.connection, this.server, {required this.console});

  final MachineConnection connection;
  final ServerId server;
  final bool console;

  static const int _piece = 1024 * 1024;

  Future<MachineFrame> _ask(String method, Map<String, Object?> fields) async {
    try {
      return await connection.request(method, <String, Object?>{
        'profile': server.profile.shortName,
        'instance': server.name,
        'console': console,
        ...fields,
      });
    } on MachineOffline {
      throw const LogUnreachable();
    } on MachineFailure catch (error) {
      throw FileSystemException(error.message);
    }
  }

  @override
  Future<OpenLog> open() async {
    final MachineFrame stat = await _ask('log.stat', <String, Object?>{
      'head': LogSource.headBytes,
    });
    if (!stat.head.containsKey('length')) {
      throw const FileSystemException('No log yet');
    }
    return _OpenMachineLog(this, stat.value<int>('length'), stat.bytes);
  }
}

final class _OpenMachineLog implements OpenLog {
  _OpenMachineLog(this._log, this.length, this.head);

  final MachineLog _log;

  @override
  final int length;

  @override
  final Uint8List head;

  @override
  Future<Uint8List> read(int from, int count) async {
    final BytesBuilder bytes = BytesBuilder(copy: false);
    while (bytes.length < count) {
      final MachineFrame piece = await _log._ask('log.read', <String, Object?>{
        'from': from + bytes.length,
        'count': math.min(MachineLog._piece, count - bytes.length),
      });
      if (piece.bytes.isEmpty) break;
      bytes.add(piece.bytes);
    }
    return bytes.takeBytes();
  }

  @override
  Future<void> close() async {}
}
