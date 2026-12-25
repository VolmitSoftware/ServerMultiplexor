import 'dart:io';

import 'package:multiplexor/services/monitor/console_log.dart';
import 'package:multiplexor/services/monitor/log_source.dart';
import 'package:multiplexor/services/monitor/console_text.dart';
import 'package:multiplexor/services/monitor/console_view.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

final MonitorTheme plainTheme = MonitorTheme.plain();
final MonitorTheme colorTheme = MonitorTheme.detect(
  env: <String, String>{'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

ConsoleLog live(Iterable<String> lines) => ConsoleLog.live()..append(lines);

List<String> numbers(int from, int to) => <String>[
  for (int i = from; i < to; i++) 'line $i',
];

void main() {
  ConsolePage show(ConsoleView view, {int width = 40, int height = 5}) =>
      view.layout(width: width, height: height, wrap: true, theme: plainTheme);
  List<String> texts(ConsolePage page) => page.rows
      .map((ConsoleRow row) => Ansi.strip(row.text))
      .toList(growable: false);

  test('follows new output until scrolled, then holds its place', () {
    final ConsoleView view = ConsoleView(console: live(numbers(0, 20)));
    expect(texts(show(view)), numbers(15, 20));
    view.scroll(3);
    expect(texts(show(view)), numbers(12, 17));

    view.console.append(numbers(20, 24));
    final ConsolePage page = show(view);
    expect(texts(page), numbers(12, 17));
    expect(page.fresh, 4);
    expect(page.following, isFalse);

    view.scroll(-100);
    expect(texts(show(view)), numbers(19, 24));
    expect(show(view).following, isTrue);
    view.console.append(numbers(24, 25));
    expect(texts(show(view)).last, 'line 24');
  });

  test('scrolling stops at the first line without a gap', () {
    final ConsoleView view = ConsoleView(console: live(numbers(0, 8)));
    show(view);
    view.scroll(500);
    expect(texts(show(view)), numbers(0, 5));
    view.scroll(-1);
    expect(texts(show(view)), numbers(1, 6));
    view.toEnd();
    view.page(1);
    expect(texts(show(view)), numbers(0, 5));
  });

  test('a log shorter than the pane never scrolls', () {
    final ConsoleView view = ConsoleView(console: live(numbers(0, 3)));
    expect(show(view).scrolls, isFalse);
    view.scroll(1);
    expect(show(view).following, isTrue);
    expect(texts(show(view)), numbers(0, 3));
  });

  test('wrapped lines scroll row by row and survive a resize', () {
    final ConsoleView view = ConsoleView(
      console: live(<String>['first', 'word ' * 20, 'last']),
    );
    final ConsolePage wide = show(view, width: 30, height: 3);
    expect(texts(wide).last, 'last');
    expect(wide.rows.first.first, isFalse);
    view.scroll(1);
    expect(texts(show(view, width: 30, height: 3)), isNot(contains('last')));
    view.scroll(50);
    expect(texts(show(view, width: 30, height: 3)).first, 'first');
    expect(texts(show(view, width: 200, height: 3)), hasLength(3));
  });

  test('tabs filter by level and keep the header short', () {
    final ConsoleView view = ConsoleView(
      console: live(<String>['captured']),
      log: live(<String>[
        '[19:29:32] [Server thread/INFO]: [Iris] ready',
        '[19:29:33] [Server thread/WARN]: slow tick',
        '[19:29:34] [Worker-3/ERROR]: failed',
        '\tat a.b.C.d(C.java:1)',
      ]),
    );
    expect(texts(show(view)), <String>['captured']);
    view.tab = ConsoleTab.log;
    expect(texts(show(view, width: 60)), <String>[
      '19:29:32 [Iris] ready',
      '19:29:33 WARN slow tick',
      '19:29:34 ERROR failed',
      '    at a.b.C.d(C.java:1)',
    ]);
    view.tab = ConsoleTab.errors;
    expect(texts(show(view, width: 60)), hasLength(2));
    view.tab = ConsoleTab.warnings;
    expect(texts(show(view, width: 60)), hasLength(3));
  });

  test('the level tabs know how many lines they hold', () {
    final ConsoleView view = ConsoleView(
      console: ConsoleLog.live()
        ..append(<String>['a', 'WARN b', 'ERROR c', 'ERROR d']),
    );
    expect(view.countOf(ConsoleTab.console), isNull);
    expect(view.countOf(ConsoleTab.warnings), (lines: 3, more: false));
    expect(view.countOf(ConsoleTab.errors), (lines: 2, more: false));
  });

  test('scrolling and new counts work inside a filtered tab', () {
    final ConsoleLog log = live(<String>[
      for (int i = 0; i < 40; i++)
        '[10:00:00] [main/${i.isEven ? 'INFO' : 'ERROR'}]: n$i',
    ]);
    final ConsoleView view = ConsoleView(
      console: live(const <String>[]),
      log: log,
    )..tab = ConsoleTab.errors;
    expect(texts(show(view)).last, '10:00:00 ERROR n39');
    view.scroll(2);
    expect(texts(show(view)).last, '10:00:00 ERROR n35');
    log.append(<String>[
      '[10:00:01] [main/INFO]: quiet',
      '[10:00:01] [main/ERROR]: loud',
    ]);
    expect(show(view).fresh, 1);
    expect(texts(show(view)).last, '10:00:00 ERROR n35');
  });

  test('search walks matches from the newest upwards and wraps', () {
    final ConsoleView view = ConsoleView(
      console: live(<String>[
        for (int i = 0; i < 100; i++) i % 30 == 5 ? 'HIT $i' : 'line $i',
      ]),
    );
    show(view);
    view.find('hit');
    expect(view.matches, hasLength(4));
    expect(view.matchNumber, 4);
    expect(texts(show(view)), contains('HIT 95'));
    view.nextMatch(1);
    expect(view.matchNumber, 3);
    expect(texts(show(view)), contains('HIT 65'));
    view.nextMatch(-1);
    view.nextMatch(-1);
    expect(view.matchNumber, 1);
    expect(texts(show(view)), contains('HIT 5'));
    view.find('nothing');
    expect(view.matchNumber, 0);
    expect(view.matches, isEmpty);
  });

  test('a match outside the loaded part is found by reading further', () async {
    final Directory directory = Directory.systemTemp.createTempSync('view');
    addTearDown(() => directory.deleteSync(recursive: true));
    final File file = File('${directory.path}/log')
      ..writeAsStringSync(
        <String>['NEEDLE\n', for (int i = 0; i < 900; i++) 'l$i\n'].join(),
      );
    final ConsoleView view = ConsoleView(
      console: ConsoleLog(FileLog(file.path), tailBytes: 200, chunkBytes: 700),
    );
    await view.console.poll();
    show(view);
    expect(view.wantsOlder, isFalse);
    view.find('needle');
    int reads = 0;
    while (view.wantsOlder && reads < 50) {
      reads++;
      await view.source.loadOlder();
      view.resumeSearch();
    }
    expect(reads, greaterThan(1));
    expect(texts(show(view)).first, 'NEEDLE');
  });

  test('looking back asks for older lines before the top is reached', () async {
    final Directory directory = Directory.systemTemp.createTempSync('view');
    addTearDown(() => directory.deleteSync(recursive: true));
    final File file = File('${directory.path}/log')
      ..writeAsStringSync(numbers(0, 2000).join('\n'));
    final ConsoleView view = ConsoleView(
      console: ConsoleLog(FileLog(file.path), tailBytes: 900, chunkBytes: 900),
    );
    await view.console.poll();
    final ConsolePage page = show(view);
    expect(page.start, greaterThan(0.9));
    view.scroll(500);
    expect(view.wantsOlder, isTrue);
    final String top = texts(show(view)).first;
    await view.source.loadOlder();
    expect(texts(show(view)).first, top);
    view.seek(0);
    while (view.wantsOlder) {
      await view.source.loadOlder();
      view.seek(0);
      show(view);
    }
    expect(texts(show(view)).first, 'line 0');
  });

  test('a restarted log is followed from its end', () async {
    final Directory directory = Directory.systemTemp.createTempSync('view');
    addTearDown(() => directory.deleteSync(recursive: true));
    final File file = File('${directory.path}/log')
      ..writeAsStringSync('${numbers(0, 50).join('\n')}\n');
    final ConsoleView view = ConsoleView(
      console: ConsoleLog(FileLog(file.path)),
    );
    await view.console.poll();
    show(view);
    view.scroll(20);
    file.writeAsStringSync('fresh start\n');
    await view.console.poll();
    expect(texts(show(view)), <String>['fresh start']);
    expect(show(view).following, isTrue);
  });

  test('copying takes the selected lines whole, or what is on screen', () {
    final ConsoleView view = ConsoleView(
      console: live(<String>['a ' * 60, 'b', 'c', 'd']),
    );
    show(view, height: 3);
    expect(view.copyLines(), <String>['b', 'c', 'd']);
    view
      ..selectRow(2)
      ..selectRow(1, extend: true);
    expect(view.copyLines(), <String>['c', 'd']);
    view.clearSelection();
    show(view, height: 4);
    expect(view.copyLines().first, 'a ' * 60);
  });

  test('wrapping keeps colors, words and wide characters intact', () {
    final List<String> rows = wrapConsoleText(
      '\x1b[31mthe quick brown fox jumps over\x1b[0m the lazy dog',
      30,
    );
    expect(rows, hasLength(2));
    expect(rows.first, startsWith('\x1b[31m'));
    expect(rows.first, endsWith(Ansi.reset));
    expect(
      rows.map(Ansi.strip).join(' ').replaceAll(RegExp(' +'), ' '),
      'the quick brown fox jumps over the lazy dog',
    );
    for (final String row in wrapConsoleText('\u4e16' * 40, 25)) {
      expect(Ansi.visibleLength(row), lessThanOrEqualTo(25));
    }
    expect(wrapConsoleText('x' * 10, 1), hasLength(10));
  });

  test('a highlight survives color changes inside the match', () {
    final String text = highlightConsoleText(
      'say \x1b[31mHe\x1b[0mllo you',
      'hello',
      on: '<',
      off: '>',
    );
    expect(
      Ansi.strip(text).replaceAll('<', '').replaceAll('>', ''),
      'say Hello you',
    );
    expect(text, 'say \x1b[31m<He\x1b[0m<llo> you');
  });

  test('levels color text that has no color of its own', () {
    final ConsoleView view = ConsoleView(
      console: live(<String>['[1:00:00 WARN]: x', '[10:00:00 WARN]: careful']),
    );
    final ConsolePage page = view.layout(
      width: 60,
      height: 2,
      wrap: true,
      theme: colorTheme,
    );
    expect(page.rows.last.text, contains(colorTheme.warn));
    expect(Ansi.strip(page.rows.last.text), '10:00:00 WARN careful');
  });
}
