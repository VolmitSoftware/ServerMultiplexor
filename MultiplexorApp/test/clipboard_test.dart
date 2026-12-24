import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/utils/terminal/clipboard.dart';
import 'package:test/test.dart';

final class _Sink implements StreamConsumer<List<int>> {
  final List<int> bytes = <int>[];

  @override
  Future<void> addStream(Stream<List<int>> stream) =>
      stream.forEach(bytes.addAll);

  @override
  Future<void> close() async {}
}

final class _Process implements Process {
  _Process(this._sink, this._code);

  final _Sink _sink;
  final int _code;

  @override
  late final IOSink stdin = IOSink(_sink);

  @override
  Future<int> get exitCode async => _code;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late List<String> tried;
  late _Sink sink;
  Clipboard clipboard(String platform, Map<String, int> codes) => Clipboard(
    platform: platform,
    start: (String executable, List<String> arguments) async {
      tried.add(executable);
      final int? code = codes[executable];
      if (code == null) throw ProcessException(executable, arguments);
      return _Process(sink, code);
    },
  );
  setUp(() {
    tried = <String>[];
    sink = _Sink();
  });

  test('hands the text to the clipboard tool of the system', () async {
    expect(
      await clipboard('macos', <String, int>{'pbcopy': 0}).copy('Größe 1'),
      isNull,
    );
    expect(utf8.decode(sink.bytes), 'Größe 1');
    expect(tried, <String>['pbcopy']);
  });

  test('tries the next tool when one is missing or fails', () async {
    expect(
      await clipboard('linux', <String, int>{'xclip': 1, 'xsel': 0}).copy('x'),
      isNull,
    );
    expect(tried, <String>['wl-copy', 'xclip', 'xsel']);
  });

  test('asks the terminal itself when no tool runs', () async {
    final String? sequence = await clipboard(
      'linux',
      const <String, int>{},
    ).copy('line one\nline two');
    expect(sequence, startsWith('\x1b]52;c;'));
    expect(sequence, endsWith('\x07'));
    expect(
      utf8.decode(base64.decode(sequence!.substring(7, sequence.length - 1))),
      'line one\nline two',
    );
  });
}
