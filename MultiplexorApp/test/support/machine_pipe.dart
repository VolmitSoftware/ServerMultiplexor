import 'dart:async';
import 'dart:typed_data';

import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/machines/machine_connection.dart';
import 'package:multiplexor/services/machines/machine_server.dart';

Machine testMachine() => Machine(
  id: 'pc',
  name: 'PC',
  target: 'me@pc',
  system: MachineSystem.linux,
  architecture: 'x64',
  root: '/srv/multiplexor',
  executable: '/srv/multiplexor/multiplexor',
);

/// A [MachineServer] on the other end of two pipes.
final class MachinePipe implements MachineChannel {
  MachinePipe(MachineServer server) {
    done = server.serve(_toServer.stream, (Uint8List bytes) {
      if (!_toClient.isClosed) _toClient.add(bytes);
    });
  }

  final StreamController<List<int>> _toServer = StreamController<List<int>>();
  final StreamController<List<int>> _toClient = StreamController<List<int>>();
  late final Future<void> done;

  @override
  Stream<List<int>> get input => _toClient.stream;

  @override
  void send(Uint8List bytes) {
    if (!closed) _toServer.add(bytes);
  }

  @override
  Future<String> get problem async => 'pipe cut';

  @override
  Future<void> close() async => cut();

  bool get closed => _toServer.isClosed;

  void cut() {
    unawaited(_toServer.close());
    unawaited(_toClient.close());
  }
}
