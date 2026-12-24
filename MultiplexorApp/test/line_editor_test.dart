import 'package:multiplexor/utils/prompt/line_editor.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:test/test.dart';

void main() {
  const TermEvent left = TermEvent(TermEventKind.arrowLeft);
  const TermEvent right = TermEvent(TermEventKind.arrowRight);
  const TermEvent backspace = TermEvent(TermEventKind.backspace);

  test('set replaces the text and leaves the caret at its end', () {
    final LineEditor editor = LineEditor()..set('paper');
    expect(editor.text, 'paper');
    expect(editor.cursor, 5);
    editor.set('ab');
    expect(editor.characters, <String>['a', 'b']);
    expect(editor.cursor, 2);
  });

  test('insert writes at the caret', () {
    final LineEditor editor = LineEditor()..set('ac');
    expect(editor.handle(left), isTrue);
    editor.insert('b!');
    expect(editor.text, 'ab!c');
    expect(editor.cursor, 3);
  });

  test('clear empties the line', () {
    final LineEditor editor = LineEditor()
      ..set('restart')
      ..clear();
    expect(editor.text, isEmpty);
    expect(editor.cursor, 0);
  });

  test('a combining mark joins the character before the caret', () {
    final LineEditor editor = LineEditor()..set('Jose\u0301');
    expect(editor.characters, <String>['J', 'o', 's', 'e\u0301']);
    expect(editor.handle(backspace), isTrue);
    expect(editor.text, 'Jos');
  });

  test('editing keys are consumed even at the ends of the line', () {
    final LineEditor editor = LineEditor();
    for (final TermEventKind kind in <TermEventKind>[
      TermEventKind.backspace,
      TermEventKind.delete,
      TermEventKind.arrowLeft,
      TermEventKind.arrowRight,
      TermEventKind.home,
      TermEventKind.end,
    ]) {
      expect(editor.handle(TermEvent(kind)), isTrue, reason: kind.name);
    }
    expect(editor.text, isEmpty);
    expect(editor.cursor, 0);
  });

  test('other keys are left to the caller', () {
    final LineEditor editor = LineEditor()..set('say hi');
    for (final TermEventKind kind in <TermEventKind>[
      TermEventKind.enter,
      TermEventKind.escape,
      TermEventKind.tab,
      TermEventKind.ctrlC,
      TermEventKind.ctrlK,
      TermEventKind.arrowUp,
      TermEventKind.arrowDown,
      TermEventKind.pageUp,
      TermEventKind.pageDown,
      TermEventKind.mouseDown,
      TermEventKind.mouseUp,
      TermEventKind.wheelUp,
      TermEventKind.cursorReport,
      TermEventKind.unknown,
    ]) {
      expect(editor.handle(TermEvent(kind)), isFalse, reason: kind.name);
    }
    expect(editor.text, 'say hi');
    expect(editor.cursor, 6);
  });

  test('typing, delete, home and end edit around the caret', () {
    final LineEditor editor = LineEditor();
    expect(
      editor.handle(const TermEvent(TermEventKind.char, char: 'b')),
      isTrue,
    );
    editor.handle(const TermEvent(TermEventKind.home));
    editor.handle(const TermEvent(TermEventKind.char, char: 'a'));
    expect(editor.text, 'ab');
    editor.handle(const TermEvent(TermEventKind.delete));
    expect(editor.text, 'a');
    editor.handle(const TermEvent(TermEventKind.end));
    editor.handle(right);
    expect(editor.cursor, 1);
  });

  test('Alt moves and deletes by word', () {
    final LineEditor editor = LineEditor()..set('say hello there');
    editor.handle(const TermEvent(TermEventKind.arrowLeft, alt: true));
    expect(editor.cursor, 10);
    editor.handle(const TermEvent(TermEventKind.backspace, alt: true));
    expect(editor.text, 'say there');
    expect(editor.cursor, 4);
    editor.handle(const TermEvent(TermEventKind.arrowRight, alt: true));
    expect(editor.cursor, 9);
  });
}
