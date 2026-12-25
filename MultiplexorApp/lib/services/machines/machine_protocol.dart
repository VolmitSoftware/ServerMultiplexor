/// What travels between two Multiplexors: one JSON line per message, followed
/// by raw bytes when the line has a `bytes` count.
library;

import 'dart:convert';
import 'dart:typed_data';

/// Raised with every change to the messages. Both sides must agree.
const int machineProtocol = 1;

/// Starts the first line of `serve`. Anything a login script prints before it
/// is skipped.
const String machineGreeting = 'MULTIPLEXOR-MACHINE ';

const int maxMachineLine = 64 * 1024 * 1024;
const int maxMachineBytes = 16 * 1024 * 1024;
const int _maxNoise = 1024 * 1024;

final class MachineFrame {
  MachineFrame(this.head, [Uint8List? bytes]) : bytes = bytes ?? Uint8List(0);

  final Map<String, Object?> head;
  final Uint8List bytes;

  int get id => head['id']! as int;

  T value<T>(String key) {
    final Object? value = head[key];
    if (value is T) return value;
    throw FormatException('Invalid machine message: $key');
  }

  List<String> strings(String key) => <String>[
    for (final Object? item in value<List<Object?>>(key)) item! as String,
  ];
}

Uint8List encodeMachineFrame(MachineFrame frame) {
  if (frame.bytes.length > maxMachineBytes) {
    throw ArgumentError('A machine message holds up to $maxMachineBytes bytes');
  }
  final Uint8List line = utf8.encode(
    jsonEncode(<String, Object?>{
      ...frame.head,
      if (frame.bytes.isNotEmpty) 'bytes': frame.bytes.length,
    }),
  );
  if (line.length > maxMachineLine) {
    throw StateError(
      'Too much data for one message '
      '(${line.length >> 20} of ${maxMachineLine >> 20} MiB)',
    );
  }
  final BytesBuilder out = BytesBuilder(copy: false)
    ..add(line)
    ..addByte(0x0a);
  if (frame.bytes.isNotEmpty) out.add(frame.bytes);
  return out.takeBytes();
}

/// Turns a byte stream back into messages, however it was cut up.
final class MachineFrameDecoder {
  /// With [greeting], everything before the first line of `serve` is dropped
  /// and that line comes out as the first message.
  MachineFrameDecoder({bool greeting = false}) : _greeting = greeting;

  bool _greeting;
  Uint8List _buffer = Uint8List(0);
  int _length = 0;

  /// How far the buffer was searched for the end of a line.
  int _searched = 0;
  int _noise = 0;
  Map<String, Object?>? _head;

  List<MachineFrame> add(List<int> chunk) {
    _append(chunk);
    final List<MachineFrame> frames = <MachineFrame>[];
    int start = 0;
    while (true) {
      final Map<String, Object?>? head = _head;
      if (head != null) {
        final int count = head['bytes']! as int;
        if (_length - start < count) break;
        frames.add(
          MachineFrame(
            head,
            Uint8List.fromList(
              Uint8List.sublistView(_buffer, start, start + count),
            ),
          ),
        );
        start += count;
        _head = null;
        _searched = start;
        continue;
      }
      int end = _searched < start ? start : _searched;
      while (end < _length && _buffer[end] != 0x0a) {
        end++;
      }
      if (end == _length) {
        _searched = end;
        if (end - start > maxMachineLine) {
          throw const FormatException('Machine message too long');
        }
        break;
      }
      final Uint8List line = Uint8List.sublistView(_buffer, start, end);
      start = end + 1;
      _searched = start;
      if (_greeting) {
        final String text = utf8.decode(line, allowMalformed: true);
        final int at = text.indexOf(machineGreeting);
        if (at < 0) {
          _noise += line.length;
          if (_noise > _maxNoise) {
            throw const FormatException('Multiplexor did not answer');
          }
          continue;
        }
        _greeting = false;
        frames.add(
          MachineFrame(_object(text.substring(at + machineGreeting.length))),
        );
        continue;
      }
      final Map<String, Object?> parsed = _object(utf8.decode(line));
      final Object? count = parsed['bytes'];
      if (count == null) {
        frames.add(MachineFrame(parsed));
      } else if (count is int && count >= 0 && count <= maxMachineBytes) {
        _head = parsed;
      } else {
        throw const FormatException('Invalid machine message size');
      }
    }
    _buffer.setRange(0, _length - start, _buffer, start);
    _length -= start;
    _searched = _searched < start ? 0 : _searched - start;
    return frames;
  }

  void _append(List<int> chunk) {
    final int needed = _length + chunk.length;
    if (needed > _buffer.length) {
      int size = _buffer.length < 4096 ? 4096 : _buffer.length;
      while (size < needed) {
        size *= 2;
      }
      _buffer = Uint8List(size)..setRange(0, _length, _buffer);
    }
    _buffer.setRange(_length, needed, chunk);
    _length = needed;
  }

  static Map<String, Object?> _object(String text) {
    final Object? value = jsonDecode(text);
    if (value is Map<String, Object?>) return value;
    throw const FormatException('Invalid machine message');
  }
}
