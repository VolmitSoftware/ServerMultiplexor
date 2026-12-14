import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Mirrors vanilla Minecraft RCON: UTF-8 bodies, replies split into 4096-byte
/// frames, "Unknown request" answers for other packet types, and a dropped
/// connection when one read carries more than one packet.
class FakeRcon {
  FakeRcon._(
    this._server,
    this._password,
    this._response,
    this._onCommand,
    this._rawReply,
  ) {
    _server.listen(_handle);
  }

  static Future<FakeRcon> start({
    required String password,
    String response = '',
    String? Function(String command)? onCommand,
    List<int>? Function(String command)? rawReply,
  }) async {
    final ServerSocket server = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    return FakeRcon._(server, password, response, onCommand, rawReply);
  }

  final ServerSocket _server;
  final String _password;
  final String _response;
  final String? Function(String command)? _onCommand;
  final List<int>? Function(String command)? _rawReply;
  final List<Socket> _clients = <Socket>[];

  int acceptCount = 0;

  int get port => _server.port;

  int get liveClientCount => _clients.length;

  void _handle(Socket socket) {
    acceptCount++;
    _clients.add(socket);
    final List<int> buffer = <int>[];
    socket.listen(
      (Uint8List data) {
        buffer.addAll(data);
        while (buffer.length >= 4) {
          final int length = _readInt32LE(buffer, 0);
          if (buffer.length - 4 < length) {
            break;
          }
          if (buffer.length - 4 > length) {
            // Vanilla reads one packet per read and hangs up on extra bytes.
            _clients.remove(socket);
            socket.destroy();
            return;
          }
          final int id = _readInt32LE(buffer, 4);
          final int type = _readInt32LE(buffer, 8);
          final String body = utf8.decode(
            buffer.sublist(12, 4 + length - 2),
            allowMalformed: true,
          );
          buffer.removeRange(0, 4 + length);
          if (type == 3) {
            final bool authenticated = body == _password;
            // Paper sends an empty value before the authentication response.
            socket.add(_packet(id, 0, ''));
            socket.add(_packet(authenticated ? id : -1, 2, ''));
          } else if (type == 2) {
            final List<int>? raw = _rawReply?.call(body);
            if (raw != null) {
              socket.add(raw);
              continue;
            }
            final String? Function(String command)? handler = _onCommand;
            final String? response = handler == null
                ? _response
                : handler(body);
            if (response == null) {
              _clients.remove(socket);
              socket.destroy();
              return;
            }
            _reply(socket, id, response);
          } else {
            _reply(socket, id, 'Unknown request ${type.toRadixString(16)}');
          }
        }
      },
      onError: (Object _) {},
      onDone: () => _clients.remove(socket),
    );
  }

  static void _reply(Socket socket, int id, String response) {
    final List<int> bytes = utf8.encode(response);
    int offset = 0;
    do {
      final int end = offset + 4096 < bytes.length
          ? offset + 4096
          : bytes.length;
      socket.add(_frame(id, 0, bytes.sublist(offset, end)));
      offset = end;
    } while (offset < bytes.length);
  }

  // Send EOF and keep reading until the pool closes its end of each socket.
  Future<void> finishReplies() async {
    for (final socket in _clients.toList()) {
      await socket.close();
    }
  }

  Future<void> dropClients() async {
    final List<Socket> clients = List<Socket>.from(_clients);
    _clients.clear();
    for (final Socket socket in clients) {
      socket.destroy();
    }
  }

  Future<void> close() async {
    await dropClients();
    await _server.close();
  }
}

List<int> _int32LE(int value) => <int>[
  value & 0xFF,
  (value >> 8) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 24) & 0xFF,
];

List<int> _packet(int id, int type, String body) =>
    _frame(id, type, utf8.encode(body));

List<int> _frame(int id, int type, List<int> bytes) {
  final int length = 4 + 4 + bytes.length + 2;
  return <int>[
    ..._int32LE(length),
    ..._int32LE(id),
    ..._int32LE(type),
    ...bytes,
    0,
    0,
  ];
}

int _readInt32LE(List<int> bytes, int offset) {
  final int value =
      bytes[offset] |
      (bytes[offset + 1] << 8) |
      (bytes[offset + 2] << 16) |
      (bytes[offset + 3] << 24);
  return value >= 0x80000000 ? value - 0x100000000 : value;
}
