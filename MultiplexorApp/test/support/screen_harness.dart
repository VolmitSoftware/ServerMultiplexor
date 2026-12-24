import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/utils/terminal/term_io.dart';
import 'package:test/fake.dart';

/// Runs a full-screen loop against a terminal in memory. Keys go in with
/// [type]; [screen] is what a person would see.
final class ScreenHarness {
  ScreenHarness({int columns = 120, int lines = 36})
    : _output = _ScreenStdout(columns, lines);

  final _KeyStdin _input = _KeyStdin();
  final _ScreenStdout _output;

  /// The rows on screen.
  List<String> get rows =>
      _output.cells.map((List<String> row) => row.join()).toList();

  String get screen => rows.join('\n');

  /// Everything written, escape sequences included.
  String get raw => _output.buffer.toString();

  Future<T> run<T>(Future<T> Function() body) => IOOverrides.runZoned(
    () async {
      final TermIo io = TermIo.instance;
      try {
        return await body();
      } finally {
        io.restoreTerminal();
      }
    },
    stdin: () => _input,
    stdout: () => _output,
  );

  void type(String keys) => _input.add(keys);

  /// Ends the input, as closing the terminal window does.
  void close() => _input.closed = true;

  /// Presses and releases the left button on the first cell of [text].
  void click(String text) {
    final (int row, int column) = find(text);
    type('\x1b[<0;$column;${row}M\x1b[<0;$column;${row}m');
  }

  /// Moves the pointer over [text] without a button held.
  void point(String text) {
    final (int row, int column) = find(text);
    type('\x1b[<35;$column;${row}M');
  }

  /// Presses and releases the right button on [text].
  void rightClick(String text) {
    final (int row, int column) = find(text);
    type('\x1b[<2;$column;${row}M\x1b[<2;$column;${row}m');
  }

  /// The 1-based cell where [text] starts.
  (int, int) find(String text) {
    for (final (int index, String row) in rows.indexed) {
      final int column = row.indexOf(text);
      if (column >= 0) return (index + 1, column + 1);
    }
    throw StateError('"$text" is not on screen:\n$screen');
  }

  /// The first row holding [text].
  String row(String text) => rows[find(text).$1 - 1];

  Future<void> until(bool Function() met, {String? reason}) async {
    final Stopwatch waited = Stopwatch()..start();
    while (!met()) {
      if (waited.elapsed > const Duration(seconds: 10)) {
        throw StateError('${reason ?? 'Condition'} never held:\n$screen');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  Future<void> shows(String text) =>
      until(() => screen.contains(text), reason: '"$text"');

  Future<void> hides(String text) =>
      until(() => !screen.contains(text), reason: 'no "$text"');

  /// Types [keys] and waits until they were read and drawn.
  Future<void> press(String keys) async {
    type(keys);
    await settled();
  }

  Future<void> settled() async {
    await until(() => _input.empty, reason: 'All keys read');
    final int reads = _input.idleReads;
    await until(() => _input.idleReads > reads + 3, reason: 'An idle loop');
  }
}

/// Reads return at once: a key when there is one, else a silent tick.
final class _KeyStdin extends Fake implements Stdin {
  final Queue<int> _bytes = Queue<int>();
  int idleReads = 0;
  bool closed = false;

  bool get empty => _bytes.isEmpty;

  void add(String keys) => _bytes.addAll(utf8.encode(keys));

  @override
  bool get hasTerminal => true;

  @override
  bool echoMode = true;

  @override
  bool lineMode = true;

  @override
  int readByteSync() {
    if (_bytes.isNotEmpty) return _bytes.removeFirst();
    if (closed) throw const StdinException('closed');
    idleReads++;
    sleep(const Duration(milliseconds: 2));
    return -1;
  }
}

final class _ScreenStdout extends Fake implements Stdout {
  _ScreenStdout(this.terminalColumns, this.terminalLines);

  static final RegExp _token = RegExp(
    r'\x1b\][^\x07]*\x07|\x1b\[([0-9;?<>=]*)([A-Za-z])|\r|\n|[^\x1b\r\n]',
    unicode: true,
  );

  final StringBuffer buffer = StringBuffer();
  late List<List<String>> cells = _blank();
  int _row = 0;
  int _column = 0;

  @override
  final int terminalColumns;

  @override
  final int terminalLines;

  @override
  bool get hasTerminal => true;

  @override
  void write(Object? object) {
    buffer.write(object);
    _token.allMatches('$object').forEach(_apply);
  }

  @override
  void writeln([Object? object = '']) => write('$object\n');

  List<List<String>> _blank() => List<List<String>>.generate(
    terminalLines,
    (int _) => List<String>.filled(terminalColumns, ' '),
  );

  void _apply(RegExpMatch match) {
    final String parameters = match.group(1) ?? '';
    switch (match.group(2) ?? match.group(0)!) {
      case '\r':
        _column = 0;
      case '\n':
        _row = (_row + 1).clamp(0, terminalLines - 1);
      case 'H' when match.group(2) != null:
        final List<int> at = <int>[
          for (final String part in parameters.split(';'))
            int.tryParse(part) ?? 1,
        ];
        _row = (at.first - 1).clamp(0, terminalLines - 1);
        _column = at.length > 1 ? at[1] - 1 : 0;
      case 'J' when match.group(2) != null:
        cells = _blank();
      case 'K' when match.group(2) != null:
        cells[_row].fillRange(_column, terminalColumns, ' ');
      case final String glyph when match.group(2) == null && glyph.length <= 2:
        if (_column < terminalColumns) cells[_row][_column++] = glyph;
      default:
        break;
    }
  }
}
