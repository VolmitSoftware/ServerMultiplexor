import 'dart:collection';

import 'package:multiplexor/services/interactive_wizard.dart';
import 'package:multiplexor/services/projects/project_terminal.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_errors.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_service.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/prompt/prompt_layer.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

const tab = TermEvent(TermEventKind.tab);
const enter = TermEvent(TermEventKind.enter);
const escape = TermEvent(TermEventKind.escape);
const clear = TermEvent(TermEventKind.backspace, alt: true);
TermEvent type(String value) => TermEvent(TermEventKind.char, char: value);

class _Terminal implements ProjectTerminal {
  _Terminal(List<TermEvent> events, {this.columns = 80, this.lines = 24})
    : input = Queue.of(events);
  final Queue<TermEvent> input;
  final List<String> frames = [];
  int restores = 0;
  int tests = 0;
  int saves = 0;
  String get output => Ansi.strip(frames.join());
  @override
  final int columns;
  @override
  final int lines;
  @override
  bool get hasTerminal => true;
  @override
  void activate() {}
  @override
  void restore() {
    restores++;
  }

  @override
  void write(String text) {
    frames.add(text);
  }

  @override
  TermEvent? readEventTimeout(Duration timeout) =>
      input.isEmpty ? escape : input.removeFirst();

  Future<RemoteConnectionResult?> run({
    bool reject = false,
    MonitorTheme? theme,
  }) async {
    final result = await RemoteConnectionForm(
      profiles: const [],
      terminal: this,
      theme:
          theme ??
          MonitorTheme.detect(env: {'COLORTERM': 'truecolor'}, isTty: true),
      test:
          (profile, {required clientCredential, applicationCredential}) async {
            tests++;
            if (reject) {
              throw PterodactylApiException(
                statusCode: 401,
                method: 'GET',
                uri: profile.panelUri,
                message: 'error ${clientCredential.value}',
              );
            }
          },
      save:
          (profile, {required clientCredential, applicationCredential}) async {
            saves++;
            return PterodactylVerification(
              profile: profile,
              serverCount: 2,
              capabilities: const {},
              creationWarnings: const [],
            );
          },
    ).run();
    expect(restores, 1);
    expect(output, isNot(contains('ptlc_')));
    expect(output, isNot(contains('ptla_')));
    return result;
  }
}

void main() {
  final draft = [
    type('panel.example.test/server/ab123'),
    tab,
    type('ptlc_example'),
    tab,
    type('ptla_example'),
    tab,
    type('Main'),
    tab,
    tab,
  ];
  test(
    'connection overlay aligns mouse input with centered masked fields',
    () async {
      final terminal = _Terminal(
        [
          const TermEvent(TermEventKind.mouseDown, row: 12, col: 51),
          const TermEvent(TermEventKind.mouseUp, row: 12, col: 51),
          type('private-draft'),
          escape,
        ],
        columns: 120,
        lines: 36,
      );
      await PromptLayer.over(List.filled(36, 'REMOTE'), () => terminal.run());
      expect(terminal.output, contains('REMOTE'));
      expect(terminal.output, contains('New connection'));
      expect(terminal.output, contains('*******'));
      expect(terminal.output, isNot(contains('private-draft')));
      expect(terminal.saves, 0);
      expect(terminal.tests, 0);
    },
  );

  test(
    'Test leaves the draft open. Only Save returns the profile and server',
    () async {
      final form = _Terminal([...draft, enter, tab, enter]);
      final result = await form.run();
      expect(form.tests, 1);
      expect(form.saves, 1);
      expect(form.output, contains('Draft unsaved'));
      expect(result?.verification.profile.name, 'Main');
      expect(result?.verification.profile.origin, 'https://panel.example.test');
      expect(result?.server, 'ab123');
    },
  );
  test('rejection stays in the form with the client field selected', () async {
    final form = _Terminal([
      ...draft,
      enter,
      clear,
      type('ptlc_retyped'),
      tab,
      tab,
      tab,
      tab,
      enter,
      escape,
    ]);
    expect(await form.run(reject: true), isNull);
    expect(form.tests, 2);
    expect(form.saves, 0);
    expect(form.output, contains('HTTP 401'));
  });
  test(
    'setting the first URL keeps a previously entered display name',
    () async {
      final form = _Terminal([
        tab,
        tab,
        tab,
        type('Staging'),
        tab,
        tab,
        tab,
        tab,
        tab,
        type('panel.example.test'),
        tab,
        type('ptlc_example'),
        tab,
        tab,
        tab,
        tab,
        tab,
        enter,
      ]);
      final result = await form.run();
      expect(result?.verification.profile.name, 'Staging');
      expect(form.saves, 1);
    },
  );
  test('changing panel origin clears previous keys', () async {
    final form = _Terminal([
      ...draft,
      tab,
      tab,
      tab,
      clear,
      type('other.example.test'),
      tab,
      tab,
      tab,
      tab,
      tab,
      enter,
    ]);
    expect(await form.run(), isNull);
    expect(form.tests, 0);
    expect(form.output, contains('Enter a Client API key'));
  });
  test('invalid inputs never contact a panel', () async {
    for (final (url, key) in [
      ('http://host.test', 'ptlc_test'),
      ('host.test', 'ptla_wrong'),
    ]) {
      final form = _Terminal([
        type(url),
        tab,
        type(key),
        tab,
        tab,
        tab,
        tab,
        enter,
      ]);
      await form.run();
      expect(form.tests, 0);
      expect(form.saves, 0);
    }
  });
  test(
    'clicking across Test runs once and dragging onto Save does nothing',
    () async {
      final form = _Terminal([
        ...draft,
        const TermEvent(TermEventKind.mouseDown, row: 20, col: 10),
        const TermEvent(TermEventKind.mouseUp, row: 22, col: 45),
        const TermEvent(TermEventKind.mouseDown, row: 20, col: 10),
        const TermEvent(TermEventKind.mouseUp, row: 22, col: 12),
        escape,
      ]);
      expect(await form.run(), isNull);
      expect(form.tests, 1);
      expect(form.saves, 0);
    },
  );
  test('the complete form fits compact and tall terminals', () async {
    for (final (w, h) in [
      (44, 13),
      (48, 16),
      (56, 22),
      (80, 24),
      (100, 26),
      (120, 36),
    ]) {
      final form = _Terminal([escape], columns: w, lines: h);
      await form.run(theme: MonitorTheme.plainAscii());
      final lines = Ansi.strip(form.frames.first).split('\r\n');
      expect(lines, hasLength(h));
      expect(lines.map(Ansi.visibleLength).toSet(), {w});
      for (final text in [
        'Panel URL',
        'Client API key',
        'Application key',
        'CA certificate',
        'Test',
        'Save',
        'Back',
        'Esc back',
      ]) {
        expect(form.output, contains(text), reason: '$w x $h');
      }
    }
  });
}
