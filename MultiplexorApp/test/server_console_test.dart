import 'dart:async';
import 'dart:io';

import 'package:multiplexor/services/monitor/console_log.dart';
import 'package:multiplexor/services/monitor/log_source.dart';
import 'package:multiplexor/services/monitor/console_view.dart';
import 'package:multiplexor/services/monitor/server_console.dart';
import 'package:test/test.dart';

final class _Console implements ServerConsole {
  @override
  final ConsoleView view = ConsoleView(console: ConsoleLog.live());
  int polls = 0;
  int rests = 0;
  Completer<bool>? answer;

  @override
  String? get message => null;

  @override
  Future<bool> poll() {
    polls++;
    return answer?.future ?? Future<bool>.value(true);
  }

  @override
  void rest() => rests++;
}

void main() {
  group('A local console', () {
    late Directory directory;
    late File console;
    late File log;
    setUp(() {
      directory = Directory.systemTemp.createTempSync('mx-console-');
      console = File('${directory.path}/lobby.log');
      log = File('${directory.path}/latest.log');
    });
    tearDown(() => directory.deleteSync(recursive: true));

    test('reads new output of the file its tab shows', () async {
      console.writeAsStringSync('Starting\n');
      log.writeAsStringSync('[20:00:00] [Server/WARN]: Slow disk\n');
      final LogConsole server = LogConsole(
        console: FileLog(console.path),
        log: FileLog(log.path),
      );

      expect(await server.poll(), isTrue);
      expect(await server.poll(), isFalse);
      expect(server.view.console.lines.single.plain, 'Starting');
      expect(server.view.log!.lines, isEmpty);

      server.view.tab = ConsoleTab.warnings;
      expect(await server.poll(), isTrue);
      expect(server.view.log!.lines.single.level, ConsoleLevel.warn);
    });

    test('a search goes back until the text is found', () async {
      console.writeAsStringSync(
        <String>[
          'needle',
          for (int line = 0; line < 60000; line++) 'line $line of the output',
        ].join('\n'),
      );
      final LogConsole server = LogConsole(console: FileLog(console.path));
      await server.poll();
      expect(server.view.source.complete, isFalse);

      server.view.find('needle');
      expect(server.view.searching, isTrue);
      for (int read = 0; read < 20 && server.view.searching; read++) {
        await server.poll();
      }

      expect(server.view.searching, isFalse);
      expect(server.view.source.lines.first.plain, 'needle');
    });

    test('a server that never ran has no lines and no error', () async {
      final LogConsole server = LogConsole(
        console: FileLog('${directory.path}/none.log'),
      );
      expect(await server.poll(), isFalse);
      expect(server.view.console.lines, isEmpty);
    });
  });

  group('MonitorConsoles', () {
    late Map<String, _Console> opened;
    late MonitorConsoles consoles;
    setUp(() {
      opened = <String, _Console>{};
      consoles = MonitorConsoles((String id) => opened[id] = _Console());
    });

    test('coming back to a server finds the same console', () {
      final ServerConsole? lobby = consoles.show('lobby');
      consoles.show('survival');
      expect(opened['lobby']!.rests, 1);
      expect(consoles.show('lobby'), same(lobby));
      expect(opened['survival']!.rests, 1);
      expect(consoles.show(null), isNull);
      expect(opened['lobby']!.rests, 2);
    });

    test('keeps the last few and drops the one left longest', () {
      for (int server = 0; server <= MonitorConsoles.kept; server++) {
        consoles.show('s$server');
      }
      final _Console first = opened['s0']!;
      final _Console second = opened['s1']!;
      expect(first.rests, greaterThan(0));
      expect(consoles.show('s1'), same(second));
      expect(consoles.show('s0'), isNot(same(first)));
    });

    test('drops the consoles of servers that are gone', () {
      final ServerConsole? lobby = consoles.show('lobby');
      final ServerConsole? survival = consoles.show('survival');
      consoles.retain(<String>['survival']);
      expect(consoles.show('survival'), same(survival));
      expect(consoles.show('lobby'), isNot(same(lobby)));
    });

    test('a slow console does not hold up another one', () async {
      int draws = 0;
      consoles.show('far');
      opened['far']!.answer = Completer<bool>();
      consoles.poll(() => draws++);

      consoles
        ..show('near')
        ..poll(() => draws++);
      await pumpEventQueue();
      expect(opened['near']!.polls, 1);
      expect(draws, 1);

      consoles
        ..show('far')
        ..poll(() => draws++);
      expect(opened['far']!.polls, 1);
    });

    test('reads one at a time and only draws the console on screen', () async {
      int draws = 0;
      consoles
        ..show('lobby')
        ..poll(() => draws++);
      await pumpEventQueue();
      expect(draws, 1);

      consoles.show('survival');
      final _Console survival = opened['survival']!..answer = Completer<bool>();
      consoles
        ..poll(() => draws++)
        ..poll(() => draws++);
      expect(survival.polls, 1);
      consoles.show('lobby');
      survival.answer!.complete(true);
      await pumpEventQueue();
      expect(draws, 1);
    });

    test('waits between two readings of the same console', () async {
      consoles
        ..show('lobby')
        ..poll(() {});
      await pumpEventQueue();
      consoles.poll(() {});
      expect(opened['lobby']!.polls, 1);
    });

    test('player names in the output become completions', () {
      consoles.show('lobby');
      opened['lobby']!.view.console.append(<String>[
        '[20:00:00] [Server thread/INFO]: Alex joined the game',
      ]);
      expect(consoles.completion('lobby')!.plan('tell Al', 7).matches, [
        'Alex',
      ]);

      opened['lobby']!.view.console.append(<String>[
        '[20:01:00] [Server thread/INFO]: Alex left the game',
      ]);
      expect(consoles.completion('lobby')!.plan('tell Al', 7).matches, isEmpty);
      expect(consoles.completion(null), isNull);
    });
  });
}
