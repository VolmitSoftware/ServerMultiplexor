import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/utils/detached_process.dart';
import 'package:multiplexor/utils/windows_process_stats.dart';
import 'package:test/test.dart';

/// Splits a command line by the rules of CommandLineToArgvW.
List<String> _split(String line) {
  final List<String> words = <String>[];
  final StringBuffer word = StringBuffer();
  bool quoted = false;
  bool open = false;
  for (int index = 0; index < line.length; index++) {
    int slashes = 0;
    while (index < line.length && line[index] == r'\') {
      slashes++;
      index++;
    }
    if (index < line.length && line[index] == '"') {
      word.write(r'\' * (slashes ~/ 2));
      open = true;
      if (slashes.isOdd) {
        word.write('"');
      } else {
        quoted = !quoted;
      }
      continue;
    }
    word.write(r'\' * slashes);
    if (slashes > 0) open = true;
    if (index >= line.length) break;
    if (line[index] == ' ' && !quoted) {
      if (open) words.add('$word');
      word.clear();
      open = false;
    } else {
      word.write(line[index]);
      open = true;
    }
  }
  if (open) words.add('$word');
  return words;
}

void main() {
  test('a Windows program reads back every argument', () {
    for (final List<String> words in <List<String>>[
      <String>[r'C:\Developer\multiplexor.exe', 'runtime', 'host', 'lobby'],
      <String>[r'C:\Program Files\mx.exe', '--root', r'C:\My Servers\'],
      <String>['mx', '', 'say "hi"', r'back\slash', r'end\\', r'a\"b c\'],
    ]) {
      expect(_split(windowsCommandLine(words)), words);
    }
  });

  test('the launch script keeps quotes inside its texts', () {
    final String script = windowsLaunchScript(
      r"C:\it's here\mx.exe run",
      r"C:\it's here",
    );
    expect(script, contains(r"CommandLine = 'C:\it''s here\mx.exe run'"));
    expect(script, contains(r"CurrentDirectory = 'C:\it''s here'"));
  });

  test('PowerShell gets the script as UTF-16', () {
    expect(base64Decode(encodePowerShell('é\n')), <int>[0xe9, 0, 10, 0]);
  });

  test('the program runs with only the given environment', () async {
    final Directory directory = Directory.systemTemp.createTempSync('mx-run-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final int pid = await startDetached(
      '/bin/sh',
      <String>['-c', r'echo "$GREETING${HOME:-}" > tmp; mv tmp out'],
      workingDirectory: directory.path,
      environment: const <String, String>{'GREETING': 'hello'},
    );
    expect(pid, greaterThan(0));
    final File output = File('${directory.path}/out');
    for (int wait = 0; wait < 500 && !output.existsSync(); wait++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(output.readAsStringSync(), 'hello\n');
  }, testOn: '!windows');

  test('CPU use is the share of one core between two readings', () {
    expect(cpuPercentBetween((used: 0, at: 100), (used: 50, at: 200)), 50);
    expect(cpuPercentBetween((used: 10, at: 100), (used: 410, at: 200)), 400);
    expect(cpuPercentBetween((used: 90, at: 100), (used: 10, at: 200)), 0);
    expect(cpuPercentBetween((used: 0, at: 100), (used: 5, at: 100)), 0);
  });
}
