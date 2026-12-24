import 'package:multiplexor/services/monitor/monitor_confirm.dart';
import 'package:multiplexor/services/monitor/monitor_hitbox.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

void main() {
  MonitorConfirm card([int servers = 3]) => MonitorConfirm(
    title: 'Delete $servers servers',
    action: 'Delete',
    run: () {},
    rows: <ConfirmRow>[
      for (int server = 0; server < servers; server++)
        (name: 'server-$server', detail: 'Stopped', skipped: false),
    ],
  );
  MonitorFrame draw(
    MonitorConfirm confirm, {
    int columns = 80,
    int lines = 24,
  }) => confirm.render(
    MonitorFrame(
      rows: List<String>.filled(lines, ' ' * columns),
      hitboxes: const <MonitorHitbox>[],
    ),
    columns,
    lines,
    MonitorTheme.plain(),
  );
  TermEvent key(String char) => TermEvent(TermEventKind.char, char: char);
  const TermEvent enter = TermEvent(TermEventKind.enter);

  test('Enter goes ahead unless Cancel was chosen', () {
    expect(card().handle(enter, const <MonitorHitbox>[]), isTrue);
    final MonitorConfirm confirm = card();
    expect(
      confirm.handle(
        const TermEvent(TermEventKind.arrowRight),
        const <MonitorHitbox>[],
      ),
      isNull,
    );
    expect(confirm.handle(enter, const <MonitorHitbox>[]), isFalse);
  });

  test('y, n, q, Escape and Ctrl+C answer at once', () {
    const List<MonitorHitbox> none = <MonitorHitbox>[];
    expect(card().handle(key('y'), none), isTrue);
    expect(card().handle(key('Y'), none), isTrue);
    expect(card().handle(key('n'), none), isFalse);
    expect(card().handle(key('q'), none), isFalse);
    expect(card().handle(const TermEvent(TermEventKind.escape), none), isFalse);
    expect(card().handle(const TermEvent(TermEventKind.ctrlC), none), isFalse);
    expect(card().handle(key('x'), none), isNull);
  });

  test('a long list scrolls to its last server and no further', () {
    final MonitorConfirm confirm = card(40);
    String text() => Ansi.strip(draw(confirm).rows.join('\n'));
    expect(text(), contains('server-0 '));
    expect(text(), contains('1–14 / 40'));
    for (int page = 0; page < 9; page++) {
      confirm.handle(
        const TermEvent(TermEventKind.pageDown),
        const <MonitorHitbox>[],
      );
    }
    expect(text(), contains('server-39'));
    expect(text(), contains('27–40 / 40'));
    confirm.handle(
      const TermEvent(TermEventKind.wheelUp),
      const <MonitorHitbox>[],
    );
    expect(text(), contains('26–39 / 40'));
  });

  test('a click answers only when it ends on the same button', () {
    for (final (String id, bool answer) in <(String, bool)>[
      (MonitorConfirm.yesHitId, true),
      (MonitorConfirm.noHitId, false),
    ]) {
      final MonitorConfirm confirm = card();
      final MonitorFrame frame = draw(confirm);
      final MonitorHitbox box = frame.hitboxes.firstWhere(
        (MonitorHitbox box) => box.id == id,
      );
      expect(
        Ansi.strip(frame.rows[box.row]).substring(box.colStart, box.colEnd),
        contains(answer ? 'Delete' : 'Cancel'),
      );
      TermEvent mouse(TermEventKind kind, {int? row}) =>
          TermEvent(kind, row: (row ?? box.row) + 1, col: box.colStart + 2);
      confirm.handle(mouse(TermEventKind.mouseDown), frame.hitboxes);
      expect(
        confirm.handle(mouse(TermEventKind.mouseUp, row: 0), frame.hitboxes),
        isNull,
      );
      confirm.handle(mouse(TermEventKind.mouseDown), frame.hitboxes);
      expect(
        confirm.handle(mouse(TermEventKind.mouseUp), frame.hitboxes),
        answer,
      );
    }
  });

  test('keeps the frame bounds down to a tiny terminal', () {
    for (final (int columns, int lines) in <(int, int)>[
      (80, 24),
      (56, 18),
      (40, 10),
      (30, 8),
    ]) {
      final MonitorFrame frame = draw(card(9), columns: columns, lines: lines);
      expect(frame.rows, hasLength(lines));
      expect(frame.rows.map(Ansi.visibleLength), everyElement(columns));
      final String text = Ansi.strip(frame.rows.join('\n'));
      expect(text, contains('Delete'));
      expect(text, contains('Cancel'));
    }
  });
}
