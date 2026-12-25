import 'dart:io';

import 'package:multiplexor/services/monitor/console_log.dart';
import 'package:multiplexor/services/monitor/log_source.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late File file;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('console-log-test');
    file = File('${directory.path}/latest.log');
  });
  tearDown(() => directory.deleteSync(recursive: true));

  List<String> plain(ConsoleLog log) =>
      log.lines.map((ConsoleLine line) => line.plain).toList();

  test(
    'opens at the tail and loads older parts up to the first line',
    () async {
      file.writeAsStringSync(
        <String>[for (int i = 0; i < 1000; i++) 'line $i\n'].join(),
      );
      final ConsoleLog log = ConsoleLog(
        FileLog(file.path),
        tailBytes: 200,
        chunkBytes: 1500,
      );
      expect(await log.poll(), isTrue);
      expect(plain(log).last, 'line 999');
      expect(log.lines.length, lessThan(30));
      expect(log.complete, isFalse);

      final ConsoleLine anchor = log.lines.first;
      while (await log.loadOlder()) {}
      expect(log.complete, isTrue);
      expect(plain(log), <String>[for (int i = 0; i < 1000; i++) 'line $i']);
      expect(
        log.lines.singleWhere((ConsoleLine line) => line.id == anchor.id).plain,
        anchor.plain,
      );
      final List<int> ids = log.lines.map((ConsoleLine l) => l.id).toList();
      expect(ids, List<int>.generate(1000, (int i) => ids.first + i));
    },
  );

  test('new output is appended and an unfinished line waits', () async {
    file.writeAsStringSync('one\ntw');
    final ConsoleLog log = ConsoleLog(FileLog(file.path));
    await log.poll();
    expect(plain(log), <String>['one']);
    expect(await log.poll(), isFalse);
    file.writeAsStringSync('o\nthree\n', mode: FileMode.append);
    expect(await log.poll(), isTrue);
    expect(plain(log), <String>['one', 'two', 'three']);
  });

  test('a character split between two reads is decoded whole', () async {
    final List<int> bytes = 'caf\u00e9\n'.codeUnits
        .expand((int unit) => unit == 0xe9 ? <int>[0xc3, 0xa9] : <int>[unit])
        .toList();
    file.writeAsBytesSync(bytes.sublist(0, 4));
    final ConsoleLog log = ConsoleLog(FileLog(file.path));
    await log.poll();
    file.writeAsBytesSync(bytes.sublist(4), mode: FileMode.append);
    await log.poll();
    expect(plain(log), <String>['caf\u00e9']);
  });

  test(
    'a restarted log starts over, even when it grew past the old one',
    () async {
      file.writeAsStringSync('first run\nmore\n');
      final ConsoleLog log = ConsoleLog(FileLog(file.path));
      await log.poll();
      final int generation = log.generation;
      file.writeAsStringSync('second run is longer than before\nready\n');
      await log.poll();
      expect(plain(log), <String>['second run is longer than before', 'ready']);
      expect(log.generation, greaterThan(generation));
    },
  );

  test('a missing file is empty and appears once written', () async {
    final ConsoleLog log = ConsoleLog(FileLog(file.path));
    expect(await log.poll(), isFalse);
    expect(log.available, isFalse);
    file.writeAsStringSync('hello\n');
    expect(await log.poll(), isTrue);
    expect(plain(log), <String>['hello']);
    file.deleteSync();
    expect(await log.poll(), isTrue);
    expect(log.lines, isEmpty);
  });

  test(
    'the oldest lines go first once the log is long, and can return',
    () async {
      file.writeAsStringSync('seed\n');
      final ConsoleLog log = ConsoleLog(FileLog(file.path), maxLines: 100);
      await log.poll();
      file.writeAsStringSync(
        <String>[for (int i = 0; i < 300; i++) 'n$i\n'].join(),
        mode: FileMode.append,
      );
      await log.poll();
      expect(log.lines, hasLength(75));
      expect(plain(log).last, 'n299');
      expect(log.complete, isFalse);
      await log.loadOlder();
      expect(plain(log).first, 'seed');
      expect(plain(log).last, 'n299');
    },
  );

  test('levels come from the header and cover the lines under it', () async {
    file.writeAsStringSync('''
[19:29:32] [Server thread/INFO]: [] ready
[19:29:33] [Server thread/WARN]: slow tick
  detail under the warning
[19:29:34] [Worker/ERROR]: [Iris] failed
java.lang.IllegalStateException: boom
\tat com.example.Boom.run(Boom.java:7)
Caused by: java.io.IOException: disk
\t... 3 more
[19:29:35] [Server thread/INFO]: fine again
[23Dec2026 19:29:35.120] [main/WARN] [forge/]: forge style
[19:29:36 ERROR]: paper style
''');
    final ConsoleLog log = ConsoleLog(FileLog(file.path));
    await log.poll();
    expect(log.lines.map((ConsoleLine line) => line.level), <ConsoleLevel>[
      ConsoleLevel.info,
      ConsoleLevel.warn,
      ConsoleLevel.warn,
      ConsoleLevel.error,
      ConsoleLevel.error,
      ConsoleLevel.error,
      ConsoleLevel.error,
      ConsoleLevel.error,
      ConsoleLevel.info,
      ConsoleLevel.warn,
      ConsoleLevel.error,
    ]);
  });

  test('level counts follow lines as they load, arrive and leave', () async {
    int counted(ConsoleLog log, ConsoleLevel level) =>
        log.lines.where((ConsoleLine line) => line.level == level).length;
    void agrees(ConsoleLog log) {
      expect(log.warnings, counted(log, ConsoleLevel.warn));
      expect(log.errors, counted(log, ConsoleLevel.error));
    }

    final List<String> lines = <String>[
      for (int i = 0; i < 300; i++)
        '[12:00:00] [main/${i % 5 == 0
            ? 'WARN'
            : i % 7 == 0
            ? 'ERROR'
            : 'INFO'}]: line $i\n',
    ];
    file.writeAsStringSync(lines.join());
    final ConsoleLog log = ConsoleLog(
      FileLog(file.path),
      tailBytes: 900,
      chunkBytes: 1500,
      maxLines: 400,
    );
    await log.poll();
    expect(log.warnings, greaterThan(0));
    agrees(log);
    while (await log.loadOlder()) {
      agrees(log);
    }
    expect(log.warnings, 60);
    file.writeAsStringSync(lines.join(), mode: FileMode.append);
    await log.poll();
    expect(log.lines.length, lessThan(600));
    agrees(log);
    file.writeAsStringSync('[12:00:00] [main/ERROR]: again\n');
    await log.poll();
    expect((log.warnings, log.errors), (0, 1));

    final ConsoleLog live = ConsoleLog.live(maxLines: 4)
      ..append(<String>['WARN a', 'ERROR b', 'WARN c', 'd', 'e']);
    agrees(live);
  });

  test('a capture without headers still marks traces and level words', () {
    final ConsoleLog log = ConsoleLog.live()
      ..append(<String>[
        'Saved the game',
        '> ',
        'WARNING: old Java',
        'java.lang.NullPointerException: x',
        '\tat a.b.C.d(C.java:1)',
        'Saved again',
      ]);
    expect(log.lines.map((ConsoleLine line) => line.level), <ConsoleLevel>[
      ConsoleLevel.info,
      ConsoleLevel.warn,
      ConsoleLevel.error,
      ConsoleLevel.error,
      ConsoleLevel.info,
    ]);
    expect(log.complete, isTrue);
  });
}
