import '../terminal/ansi.dart';
import '../terminal/term_events.dart';
import 'line_editor.dart';
import 'menu.dart';

/// Reads an editable line using the same Escape handling as menus. No cursor
/// position query is needed, so missing terminal replies cannot consume input.
///
/// [validate] returns what is wrong with the submitted text, or null to
/// accept it. A rejected line stays editable and [redraw] gets the error,
/// which the next edit clears.
String readPromptLine({
  required TermEvent Function() readEvent,
  required void Function(LineEditor line, String? error) redraw,
  String initial = '',
  String? Function(String text)? validate,
}) {
  final LineEditor line = LineEditor()..set(initial);
  redraw(line, null);
  while (true) {
    final TermEvent event = readEvent();
    switch (event.kind) {
      case TermEventKind.escape:
      case TermEventKind.ctrlC:
        throw const PromptBackNavigation();
      case TermEventKind.enter:
        final String? error = validate?.call(line.text);
        if (error == null) return line.text;
        redraw(line, error);
      default:
        if (line.handle(event)) redraw(line, null);
    }
  }
}

/// The part of an edited line to draw in a field [width] columns wide, with
/// the caret cell kept on screen: the [text] and how many columns [back] from
/// its end the caret sits. Measured in terminal columns, so wide characters
/// scroll and place the caret correctly.
({String text, int back}) promptFieldView(
  List<String> characters, {
  required int cursor,
  required int width,
  bool masked = false,
}) {
  int columnsOf(int index) =>
      masked ? 1 : Ansi.visibleLength(characters[index]);

  // The caret needs a cell of its own, so text left of it gets width - 1.
  int start = cursor;
  int used = 0;
  while (start > 0 && used + columnsOf(start - 1) <= width - 1) {
    used += columnsOf(--start);
  }
  int end = cursor;
  int back = 0;
  while (end < characters.length && used + columnsOf(end) <= width) {
    final int columns = columnsOf(end++);
    used += columns;
    back += columns;
  }
  final String text = masked
      ? '*' * (end - start)
      : characters.sublist(start, end).join();
  return (text: text, back: back);
}
