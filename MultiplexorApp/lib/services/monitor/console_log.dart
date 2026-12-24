/// A server log held as lines: the tail first, older parts on demand, new
/// output as it is written.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/theme.dart';
import 'console_text.dart';

enum ConsoleLevel { info, warn, error }

/// One line of output. [id] orders lines and never changes: older parts
/// loaded later take smaller ids, so a scroll position survives them.
final class ConsoleLine {
  ConsoleLine(this.id, this.text, this.level, {this.offset = 0});

  final int id;

  /// Printable text plus color codes, see [consoleText].
  final String text;
  final ConsoleLevel level;

  /// Where the line starts in its file.
  final int offset;

  late final String plain = Ansi.strip(text);
}

final RegExp _header = RegExp(
  r'^\[[^\]]*\] ?\[[^\]]*/(TRACE|DEBUG|INFO|WARN|ERROR|FATAL|SEVERE)\]'
  r'|^\[[^\]]* (TRACE|DEBUG|INFO|WARN|ERROR|FATAL|SEVERE)\]',
);
final RegExp _trace = RegExp(
  r'^\s+at [\w$.<>/@~-]+\(|^Caused by: |^\s*\.\.\. \d+ more'
  r'|^(?:Exception in thread .*|[\w$]+(?:\.[\w$]+)+(?:Exception|Error)\b.*)$',
);
final RegExp _errorWord = RegExp(r'\b(?:ERROR|FATAL|SEVERE)\b');
final RegExp _warnWord = RegExp(r'\b(?:WARN|WARNING)\b');

/// How severe [plain] is. A line with a log header states it; a stack trace
/// is an error; anything else continues the entry above it, [previous], when
/// the log has headers ([headed]).
({ConsoleLevel level, bool headed}) consoleLevelOf(
  String plain, {
  ConsoleLevel previous = ConsoleLevel.info,
  bool headed = false,
}) {
  final RegExpMatch? match = _header.firstMatch(plain);
  if (match != null) {
    final ConsoleLevel level = switch (match[1] ?? match[2]) {
      'WARN' => ConsoleLevel.warn,
      'ERROR' || 'FATAL' || 'SEVERE' => ConsoleLevel.error,
      _ => ConsoleLevel.info,
    };
    return (level: level, headed: true);
  }
  if (_trace.hasMatch(plain)) {
    return (
      level: headed && previous == ConsoleLevel.warn
          ? ConsoleLevel.warn
          : ConsoleLevel.error,
      headed: headed,
    );
  }
  if (headed) return (level: previous, headed: true);
  if (_errorWord.hasMatch(plain)) {
    return (level: ConsoleLevel.error, headed: false);
  }
  if (_warnWord.hasMatch(plain)) {
    return (level: ConsoleLevel.warn, headed: false);
  }
  return (level: ConsoleLevel.info, headed: false);
}

final class ConsoleLog {
  /// A log that grows on disk at [path]. Nothing is read before [poll].
  ConsoleLog(
    String this.path, {
    this.depth = ColorDepth.truecolor,
    this.tailBytes = 256 * 1024,
    this.chunkBytes = 1024 * 1024,
    this.maxLines = 120000,
  });

  /// A log fed through [append], such as a remote console.
  ConsoleLog.live({this.depth = ColorDepth.truecolor, this.maxLines = 20000})
    : path = null,
      tailBytes = 0,
      chunkBytes = 0;

  final String? path;
  final ColorDepth depth;

  /// How much is read when the log is first opened, and per older part.
  final int tailBytes;
  final int chunkBytes;

  /// Lines kept while new output arrives; the oldest go first and can be
  /// loaded again.
  final int maxLines;

  final List<ConsoleLine> lines = <ConsoleLine>[];

  /// Counts every change to [lines], so a view knows when to look again.
  int revision = 0;

  /// Counts restarts of the log: truncated, replaced or first seen.
  int generation = 0;

  /// How many of [lines] are warnings and how many are errors.
  int get warnings => _warnings;
  int _warnings = 0;
  int get errors => _errors;
  int _errors = 0;

  void _tally(Iterable<ConsoleLine> changed, int by) {
    for (final ConsoleLine line in changed) {
      if (line.level == ConsoleLevel.warn) _warnings += by;
      if (line.level == ConsoleLevel.error) _errors += by;
    }
  }

  /// Whether the file could be read at the last [poll].
  bool available = false;

  int _start = 0;
  int _end = 0;
  Uint8List _head = Uint8List(0);
  Uint8List _carry = Uint8List(0);
  bool _busy = false;
  ConsoleLevel _level = ConsoleLevel.info;
  bool _headed = false;

  /// Bytes read up to, 0 for output that is not in a file.
  int get size => _end;

  /// Whether the oldest line on disk is loaded.
  bool get complete => _start == 0;

  /// Reads what was written since the last call. Returns whether [lines]
  /// changed. A file that shrank or was replaced starts over.
  Future<bool> poll() async {
    final String? path = this.path;
    if (path == null || _busy) return false;
    _busy = true;
    RandomAccessFile? file;
    final int before = revision;
    try {
      file = await File(path).open();
      final int length = await file.length();
      final Uint8List head = await file.read(math.min(64, length));
      if (!available || length < _end || !_sameHead(head)) {
        _reset();
        available = true;
        await _openTail(file, length);
      } else if (length > _end) {
        if (length - _end > 8 * chunkBytes) {
          _reset();
          await _openTail(file, length);
        } else {
          await file.setPosition(_end);
          _take(await file.read(length - _end));
        }
      }
      _head = head;
    } on FileSystemException {
      if (available || lines.isNotEmpty) _reset();
      available = false;
    } finally {
      await _close(file);
      _busy = false;
    }
    return revision != before;
  }

  /// Loads the part before the oldest line held. Returns whether it added
  /// any.
  Future<bool> loadOlder() async {
    final String? path = this.path;
    if (path == null || _busy || complete || !available) return false;
    _busy = true;
    RandomAccessFile? file;
    try {
      file = await File(path).open();
      int from = math.max(0, _start - chunkBytes);
      Uint8List bytes;
      while (true) {
        await file.setPosition(from);
        bytes = await file.read(_start - from);
        final int newline = bytes.indexOf(0x0a);
        // A part that holds no whole line grows until it does.
        if (from == 0 || newline >= 0 && newline < bytes.length - 1) break;
        from = math.max(0, from - chunkBytes);
      }
      if (from > 0) {
        final int newline = bytes.indexOf(0x0a);
        bytes = Uint8List.sublistView(bytes, newline + 1);
        from += newline + 1;
      }
      final ({
        List<ConsoleLine> lines,
        int used,
        ConsoleLevel level,
        bool headed,
      })
      older = _parse(
        bytes,
        offset: from,
        firstId: 0,
        level: ConsoleLevel.info,
        headed: false,
      );
      final int firstId =
          (lines.isEmpty ? 0 : lines.first.id) - older.lines.length;
      lines.insertAll(0, <ConsoleLine>[
        for (final (int index, ConsoleLine line) in older.lines.indexed)
          ConsoleLine(
            firstId + index,
            line.text,
            line.level,
            offset: line.offset,
          ),
      ]);
      _start = from;
      _tally(older.lines, 1);
      if (older.lines.isEmpty) return false;
      revision++;
      return true;
    } on FileSystemException {
      return false;
    } finally {
      await _close(file);
      _busy = false;
    }
  }

  /// Adds output that did not come from a file.
  void append(Iterable<String> raw) {
    int id = lines.isEmpty ? 0 : lines.last.id + 1;
    final int before = lines.length;
    for (final String line in raw) {
      final ConsoleLine? parsed = _line(line, id, 0);
      if (parsed == null) continue;
      lines.add(parsed);
      id++;
    }
    if (lines.length == before) return;
    _tally(lines.skip(before), 1);
    _trim();
    revision++;
  }

  Future<void> _openTail(RandomAccessFile file, int length) async {
    int from = math.max(0, length - tailBytes);
    await file.setPosition(from);
    Uint8List bytes = await file.read(length - from);
    if (from > 0) {
      // The window almost always opens inside a line.
      final int newline = bytes.indexOf(0x0a);
      final int skip = newline < 0 ? bytes.length : newline + 1;
      bytes = Uint8List.sublistView(bytes, skip);
      from += skip;
    }
    _start = from;
    _end = from;
    _take(bytes);
    revision++;
  }

  /// Parses [bytes], which continue the file at [_end], and keeps an
  /// unfinished last line for the next call.
  void _take(Uint8List bytes) {
    if (bytes.isEmpty) return;
    final int offset = _end - _carry.length;
    _end += bytes.length;
    final Uint8List all = _carry.isEmpty
        ? bytes
        : (BytesBuilder(copy: false)
                ..add(_carry)
                ..add(bytes))
              .takeBytes();
    final ({List<ConsoleLine> lines, int used, ConsoleLevel level, bool headed})
    parsed = _parse(
      all,
      offset: offset,
      firstId: lines.isEmpty ? 0 : lines.last.id + 1,
      level: _level,
      headed: _headed,
    );
    _level = parsed.level;
    _headed = parsed.headed;
    _carry = Uint8List.fromList(Uint8List.sublistView(all, parsed.used));
    if (parsed.lines.isEmpty) return;
    lines.addAll(parsed.lines);
    _tally(parsed.lines, 1);
    _trim();
    revision++;
  }

  ({List<ConsoleLine> lines, int used, ConsoleLevel level, bool headed}) _parse(
    Uint8List bytes, {
    required int offset,
    required int firstId,
    required ConsoleLevel level,
    required bool headed,
  }) {
    final ConsoleLevel savedLevel = _level;
    final bool savedHeaded = _headed;
    _level = level;
    _headed = headed;
    final List<ConsoleLine> parsed = <ConsoleLine>[];
    int start = 0;
    while (true) {
      final int newline = bytes.indexOf(0x0a, start);
      if (newline < 0) break;
      final ConsoleLine? line = _line(
        utf8.decode(
          Uint8List.sublistView(bytes, start, newline),
          allowMalformed: true,
        ),
        firstId + parsed.length,
        offset + start,
      );
      if (line != null) parsed.add(line);
      start = newline + 1;
    }
    final ({List<ConsoleLine> lines, int used, ConsoleLevel level, bool headed})
    result = (lines: parsed, used: start, level: _level, headed: _headed);
    _level = savedLevel;
    _headed = savedHeaded;
    return result;
  }

  /// Null for a row that is only the server's input prompt.
  ConsoleLine? _line(String raw, int id, int offset) {
    final String text = consoleText(raw, depth: depth);
    final String plain = Ansi.strip(text);
    if (plain.trimRight() == '>') return null;
    final ({ConsoleLevel level, bool headed}) read = consoleLevelOf(
      plain,
      previous: _level,
      headed: _headed,
    );
    _level = read.level;
    _headed = read.headed;
    return ConsoleLine(id, text, read.level, offset: offset);
  }

  void _trim() {
    if (lines.length <= maxLines) return;
    final int cut = lines.length - maxLines * 3 ~/ 4;
    _tally(lines.take(cut), -1);
    lines.removeRange(0, cut);
    if (path != null) _start = lines.first.offset;
  }

  bool _sameHead(Uint8List head) {
    final int shared = math.min(head.length, _head.length);
    for (int index = 0; index < shared; index++) {
      if (head[index] != _head[index]) return false;
    }
    return true;
  }

  void _reset() {
    lines.clear();
    _warnings = 0;
    _errors = 0;
    _carry = Uint8List(0);
    _head = Uint8List(0);
    _start = 0;
    _end = 0;
    _level = ConsoleLevel.info;
    _headed = false;
    generation++;
    revision++;
  }

  static Future<void> _close(RandomAccessFile? file) async {
    try {
      await file?.close();
    } on FileSystemException {
      // The read already succeeded or failed on its own terms.
    }
  }
}
