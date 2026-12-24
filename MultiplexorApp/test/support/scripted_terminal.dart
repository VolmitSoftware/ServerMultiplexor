import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/utils/prompt/prompt_layer.dart';
import 'package:test/fake.dart';

/// Keys as a terminal sends them.
abstract final class Keys {
  static const String enter = '\r';
  static const String escape = '\x1b';
  static const String ctrlC = '\x03';
  static const String up = '\x1b[A';
  static const String down = '\x1b[B';
  static const String right = '\x1b[C';
  static const String left = '\x1b[D';
  static const String tab = '\t';
  static const String shiftTab = '\x1b[Z';
  static const String home = '\x1b[H';
  static const String backspace = '\x7f';

  /// A left click on the 1-based cell.
  static String click(int row, int column) =>
      '\x1b[<0;$column;${row}M\x1b[<0;$column;${row}m';

  /// The pointer moving over the 1-based cell without a button.
  static String move(int row, int column) => '\x1b[<35;$column;${row}M';
}

/// A terminal that types [keys] into prompts opened over an empty dashboard.
/// Reading past the last key fails like a closed input stream, so a flow that
/// asks for more than the test expects cannot hang.
final class ScriptedTerminal {
  ScriptedTerminal(List<String> keys, {this.columns = 100, this.lines = 40})
    : _input = _ScriptedStdin(keys);

  final int columns;
  final int lines;
  final _ScriptedStdin _input;
  late final _RecordedStdout _output = _RecordedStdout(columns, lines);

  /// Everything written, without its escape sequences.
  String get text => _output.buffer.toString().replaceAll(
    RegExp(r'\x1b\[[0-9;?<>=]*[A-Za-z]'),
    '',
  );

  /// The final view of every dialog, in the order they closed.
  List<String> get dialogs => _output.dialogs;

  /// The 1-based cell [text] starts at in the last dialog.
  (int, int) find(String text) {
    final List<String> rows = dialogs.last.split('\n');
    final int row = rows.indexWhere((String line) => line.contains(text));
    if (row < 0) throw StateError('"$text" is not in ${dialogs.last}');
    return (row + 1, rows[row].indexOf(text) + 1);
  }

  bool shows(String text) =>
      dialogs.any((String dialog) => dialog.contains(text));

  /// How many times a dialog changed what is on screen.
  int get frames => '\x1b[?2026h'.allMatches('${_output.buffer}').length;

  /// Whether every scripted key was read.
  bool get finished => _input.finished;

  Future<T> run<T>(Future<T> Function() flow) => IOOverrides.runZoned(
    () => PromptLayer.over(const <String>[], flow),
    stdin: () => _input,
    stdout: () => _output,
  );
}

final class _ScriptedStdin extends Fake implements Stdin {
  _ScriptedStdin(List<String> keys) {
    _pause();
    for (final String key in keys) {
      _bytes.addAll(utf8.encode(key));
      _pause();
    }
  }

  /// Idle reads between two keys. Each drain of stale input ends at its first
  /// one, so the next key waits for a prompt that keeps reading.
  void _pause() => _bytes.addAll(Iterable<int>.generate(8, (int _) => -1));

  final Queue<int> _bytes = Queue<int>();

  bool get finished => _bytes.every((int byte) => byte < 0);

  @override
  bool get hasTerminal => true;

  @override
  bool echoMode = true;

  @override
  bool lineMode = true;

  @override
  int readByteSync() {
    if (_bytes.isEmpty) throw const StdinException('No scripted key left');
    return _bytes.removeFirst();
  }
}

final class _RecordedStdout extends Fake implements Stdout {
  _RecordedStdout(this.terminalColumns, this.terminalLines);

  static final RegExp _token = RegExp(
    r'\x1b\[([0-9;?<>=]*)([A-Za-z])|\r|\n|[^\x1b\r\n]',
    unicode: true,
  );

  final StringBuffer buffer = StringBuffer();
  final List<String> dialogs = <String>[];
  late List<List<String>> _cells = _blank();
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
    for (final RegExpMatch match in _token.allMatches('$object')) {
      _apply(match);
    }
  }

  @override
  void writeln([Object? object = '']) => write('$object\n');

  List<List<String>> _blank() => List<List<String>>.generate(
    terminalLines,
    (int _) => List<String>.filled(terminalColumns, ' '),
  );

  void _apply(RegExpMatch match) {
    final String parameters = match.group(1) ?? '';
    switch (match.group(2) ?? match.group(0)) {
      case '\r':
        _column = 0;
      case '\n':
        _row = (_row + 1).clamp(0, terminalLines - 1);
      case 'H' when match.group(2) != null:
        final List<int> at = <int>[
          for (final String part in parameters.split(';'))
            int.tryParse(part) ?? 1,
        ];
        _row = at.first - 1;
        _column = at.length > 1 ? at[1] - 1 : 0;
      case 'J' when match.group(2) != null:
        _cells = _blank();
      case 'K' when match.group(2) != null:
        _cells[_row].fillRange(_column, terminalColumns, ' ');
      case 'l' when parameters == '?1049':
        dialogs.add(_cells.map((List<String> row) => row.join()).join('\n'));
      case final String glyph when match.group(2) == null:
        if (_column < terminalColumns) _cells[_row][_column++] = glyph;
      default:
        break;
    }
  }
}
