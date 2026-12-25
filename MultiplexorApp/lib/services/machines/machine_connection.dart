import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'machine.dart';
import 'machine_protocol.dart';

/// Bytes to and from a running `serve`.
abstract interface class MachineChannel {
  Stream<List<int>> get input;

  void send(Uint8List bytes);

  /// Why the channel ended, in words for the owner. Only read once [input]
  /// is done.
  Future<String> get problem;

  Future<void> close();
}

typedef MachineChannelOpener = Future<MachineChannel> Function(Machine machine);

enum MachineState { idle, connecting, online, offline, updateNeeded }

/// The machine cannot be reached, or stopped answering.
final class MachineOffline implements Exception {
  const MachineOffline(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The other side refused or failed a request.
final class MachineFailure implements Exception {
  const MachineFailure(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One connection to [machine], opened on demand and again after it dropped.
final class MachineConnection {
  MachineConnection(
    this.machine, {
    required MachineChannelOpener open,
    this.greetingTimeout = const Duration(seconds: 25),
    DateTime Function()? clock,
  }) : _open = open,
       _clock = clock ?? DateTime.now;

  Machine machine;

  /// Whether [other] is this machine, reached in the same way.
  bool reaches(Machine other) =>
      machine.id == other.id &&
      machine.target == other.target &&
      machine.port == other.port &&
      machine.identityFile == other.identityFile &&
      machine.root == other.root &&
      machine.executable == other.executable;

  final MachineChannelOpener _open;
  final Duration greetingTimeout;
  final DateTime Function() _clock;

  static const Duration firstRetry = Duration(seconds: 2);
  static const Duration lastRetry = Duration(seconds: 60);

  MachineState get state => _state;
  MachineState _state = MachineState.idle;

  /// Why the machine is not online, null while it is.
  String? get problem => _problem;
  String? _problem;

  /// What `serve` said about itself, once it has.
  Map<String, Object?> get greeting => _greeting;
  Map<String, Object?> _greeting = const <String, Object?>{};

  MachineChannel? _channel;
  Future<void>? _connecting;
  final Map<int, Completer<MachineFrame>> _pending =
      <int, Completer<MachineFrame>>{};
  int _lastId = 0;
  Duration _retry = firstRetry;
  DateTime? _retryAt;
  bool _closed = false;

  /// Sends a request, connecting first when that is due. Throws
  /// [MachineOffline] at once while a retry is still waiting.
  Future<MachineFrame> request(
    String method, [
    Map<String, Object?> fields = const <String, Object?>{},
    Uint8List? bytes,
  ]) async {
    await connect();
    final MachineChannel? channel = _channel;
    if (channel == null) {
      throw MachineOffline(_problem ?? '${machine.name} is offline');
    }
    final int id = ++_lastId;
    final Completer<MachineFrame> reply = Completer<MachineFrame>();
    _pending[id] = reply;
    channel.send(
      encodeMachineFrame(
        MachineFrame(<String, Object?>{
          ...fields,
          'id': id,
          'method': method,
        }, bytes),
      ),
    );
    final MachineFrame frame = await reply.future;
    if (frame.head['error'] case final Object error) {
      throw MachineFailure('$error');
    }
    return frame;
  }

  Future<void> connect() async {
    if (_closed) throw const MachineOffline('The connection was closed');
    if (_state == MachineState.online) return;
    final Future<void>? running = _connecting;
    if (running != null) return running;
    final DateTime? due = _retryAt;
    if (due != null && _clock().isBefore(due)) {
      throw MachineOffline(_problem ?? '${machine.name} is offline');
    }
    final Future<void> attempt = _connect();
    _connecting = attempt;
    try {
      await attempt;
    } finally {
      _connecting = null;
    }
  }

  /// Lets the next request connect without waiting for the retry time.
  void retryNow() {
    _retryAt = null;
    _retry = firstRetry;
  }

  Future<void> _connect() async {
    _state = MachineState.connecting;
    MachineChannel? channel;
    try {
      channel = await _open(machine);
      final Completer<Map<String, Object?>> greeted =
          Completer<Map<String, Object?>>();
      // The reader may fail before anyone waits for the greeting.
      greeted.future.ignore();
      unawaited(_read(channel, greeted));
      final Map<String, Object?> greeting = await greeted.future.timeout(
        greetingTimeout,
        onTimeout: () =>
            throw MachineOffline('${machine.name} did not answer in time'),
      );
      _greeting = greeting;
      if (greeting['protocol'] != machineProtocol) {
        _retryAt = _clock().add(lastRetry);
        _state = MachineState.updateNeeded;
        _problem = 'Multiplexor on ${machine.name} needs an update';
        throw MachineOffline(_problem!);
      }
      if (_closed) throw const MachineOffline('The connection was closed');
      _channel = channel;
      _state = MachineState.online;
      _problem = null;
      _retry = firstRetry;
      _retryAt = null;
    } catch (error) {
      unawaited(channel?.close());
      if (_state != MachineState.updateNeeded) _failed('$error');
      throw MachineOffline(_problem!);
    }
  }

  Future<void> _read(
    MachineChannel channel,
    Completer<Map<String, Object?>> greeted,
  ) async {
    String? broken;
    final MachineFrameDecoder decoder = MachineFrameDecoder(greeting: true);
    try {
      await for (final List<int> chunk in channel.input) {
        for (final MachineFrame frame in decoder.add(chunk)) {
          if (!greeted.isCompleted) {
            greeted.complete(frame.head);
          } else {
            _pending.remove(frame.id)?.complete(frame);
          }
        }
      }
    } catch (error) {
      broken = '$error';
      unawaited(channel.close());
    }
    final String reason = broken ?? await channel.problem;
    if (!greeted.isCompleted) {
      greeted.completeError(MachineOffline(reason));
      return;
    }
    if (!identical(channel, _channel)) return;
    _channel = null;
    _failed(reason);
    final List<Completer<MachineFrame>> waiting = _pending.values.toList();
    _pending.clear();
    for (final Completer<MachineFrame> reply in waiting) {
      reply.completeError(
        MachineOffline(
          'Lost the connection to ${machine.name}. '
          'A command it was running may still finish there.',
        ),
      );
    }
  }

  void _failed(String reason) {
    _state = MachineState.offline;
    _problem = reason;
    _retryAt = _clock().add(_retry);
    _retry = Duration(
      milliseconds: math.min(
        _retry.inMilliseconds * 2,
        lastRetry.inMilliseconds,
      ),
    );
  }

  Future<void> close() async {
    _closed = true;
    await _channel?.close();
  }
}
