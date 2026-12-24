import 'package:multiplexor/services/minecraft_console_completion.dart';
import 'package:multiplexor/services/monitor/monitor_prompt.dart';
import 'package:multiplexor/services/monitor/monitor_slash.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:test/test.dart';

import 'support/monitor_fleet.dart';

void main() {
  late MonitorPrompt prompt;

  setUp(() {
    prompt = MonitorPrompt()
      ..completion = MinecraftConsoleCompletion()
      ..suggest = (String text) => slashSuggestions(
        text,
        snapshot: fleet(),
        checked: const <String>{},
        available: (SlashCommand command) => true,
        choices: (SlashCommand command) => const <String>['one', 'two'],
      );
  });

  PromptEvent press(TermEventKind kind, {bool shift = false}) =>
      prompt.handle(TermEvent(kind, shift: shift));
  void type(String text) {
    for (final String char in text.split('')) {
      prompt.handle(TermEvent(TermEventKind.char, char: char));
    }
  }

  test('without focus every key stays with the dashboard', () {
    expect(press(TermEventKind.enter), PromptEvent.ignored);
    expect(prompt.active, isFalse);
  });

  test('a server command is sent once and can be recalled', () {
    prompt.open(PromptMode.console);
    type('say hi');
    expect(press(TermEventKind.enter), PromptEvent.submitted);
    expect(prompt.submitted, 'say hi');
    expect(prompt.text, isEmpty);
    type('list');
    press(TermEventKind.enter);
    type('dra');
    press(TermEventKind.arrowUp);
    expect(prompt.text, 'list');
    press(TermEventKind.arrowUp);
    press(TermEventKind.arrowUp);
    expect(prompt.text, 'say hi');
    press(TermEventKind.arrowDown);
    press(TermEventKind.arrowDown);
    expect(prompt.text, 'dra');
  });

  test('an empty line leaves scrolling and tab keys to the console', () {
    prompt.open(PromptMode.console);
    for (final TermEventKind kind in <TermEventKind>[
      TermEventKind.tab,
      TermEventKind.home,
      TermEventKind.end,
      TermEventKind.pageUp,
      TermEventKind.arrowLeft,
      TermEventKind.arrowUp,
    ]) {
      expect(press(kind), PromptEvent.ignored, reason: kind.name);
    }
    expect(press(TermEventKind.enter), PromptEvent.handled);
    type('x');
    expect(press(TermEventKind.arrowUp, shift: true), PromptEvent.ignored);
    expect(press(TermEventKind.home), PromptEvent.handled);
  });

  test('Tab takes the suggested rest, from history before commands', () {
    prompt.open(PromptMode.console);
    type('whi');
    expect(prompt.ghost, 'telist');
    press(TermEventKind.tab);
    expect(prompt.text, 'whitelist');
    press(TermEventKind.enter);
    type('whitelist add Notch');
    press(TermEventKind.enter);
    type('whitelist ');
    expect(prompt.ghost, 'add Notch');
    press(TermEventKind.arrowRight);
    expect(prompt.text, 'whitelist add Notch');
  });

  test('a paste is one line and is never sent by itself', () {
    prompt.open(PromptMode.console);
    final PromptEvent event = prompt.handle(
      const TermEvent(TermEventKind.paste, char: 'say a\nstop\n'),
    );
    expect(event, PromptEvent.changed);
    expect(prompt.text, 'say a stop');
  });

  test('a slash opens commands and Escape returns to the console', () {
    prompt.open(PromptMode.console);
    type('/');
    expect(prompt.mode, PromptMode.slash);
    expect(prompt.suggestions, isNotEmpty);
    expect(press(TermEventKind.escape), PromptEvent.handled);
    expect(prompt.mode, PromptMode.console);
    type('/');
    press(TermEventKind.backspace);
    expect(prompt.mode, PromptMode.console);
    expect(press(TermEventKind.escape), PromptEvent.closed);
    expect(prompt.active, isFalse);
  });

  test('Enter runs the marked command and Tab fills it in', () {
    prompt.open(PromptMode.slash, text: '/');
    type('res');
    expect(prompt.suggestions.first.label, '/restart');
    press(TermEventKind.tab);
    expect(prompt.text, '/restart ');
    type('lob');
    expect(press(TermEventKind.enter), PromptEvent.submitted);
    expect(prompt.submitted, '/restart lobby');
    expect(prompt.active, isFalse);

    prompt.open(PromptMode.slash, text: '/st');
    press(TermEventKind.arrowDown);
    press(TermEventKind.enter);
    expect(
      prompt.submitted,
      '/${prompt.suggest!('/st')[1].label.substring(1)}',
    );
  });

  test('a finished command keeps its own words', () {
    prompt.open(PromptMode.slash, text: '/stop');
    press(TermEventKind.enter);
    expect(prompt.submitted, '/stop');
    prompt.open(PromptMode.slash, text: '/stop lob*');
    press(TermEventKind.enter);
    expect(prompt.submitted, '/stop lob*');
    prompt.open(PromptMode.slash, text: '/find a b');
    press(TermEventKind.enter);
    expect(prompt.submitted, '/find a b');
  });

  test('Minecraft commands typed with a slash stay with the server', () {
    for (final String command in <String>['list', 'op', 'version', 'kill']) {
      prompt.open(PromptMode.console);
      type('/$command');
      press(TermEventKind.enter);
      expect(prompt.submitted, '/$command');
      expect(prompt.mode, PromptMode.console);
    }
  });

  test('line keys edit like a shell', () {
    prompt.open(PromptMode.find);
    type('one two');
    prompt.handle(const TermEvent(TermEventKind.control, char: 'w'));
    expect(prompt.text, 'one ');
    prompt.handle(const TermEvent(TermEventKind.control, char: 'a'));
    type('x');
    expect(prompt.text, 'xone ');
    prompt.handle(const TermEvent(TermEventKind.control, char: 'u'));
    expect(prompt.text, 'one ');
    expect(
      prompt.handle(const TermEvent(TermEventKind.control, char: 'o')),
      PromptEvent.ignored,
    );
  });

  test('Ctrl+C clears first and leaves second', () {
    prompt.open(PromptMode.console);
    type('stop');
    expect(press(TermEventKind.ctrlC), PromptEvent.changed);
    expect(prompt.text, isEmpty);
    expect(press(TermEventKind.ctrlC), PromptEvent.closed);
  });
}
