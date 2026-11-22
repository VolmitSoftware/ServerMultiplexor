import '../terminal/ansi.dart';
import '../terminal/char_width.dart';
import '../terminal/term_events.dart';
import 'menu.dart';

/// Reads an editable line using the same Escape handling as menus. No cursor
/// position query is needed, so missing terminal replies cannot consume input.
///
/// Each entry of `characters` is one on-screen character: a combining mark
/// is kept with the character it decorates, so the caret never lands between
/// them. Alt+Left/Right move by word and Alt+Backspace deletes one.
String readPromptLine({
  required TermEvent Function() readEvent,
  required void Function(List<String> characters, int cursor) redraw,
  required Never Function() onInterrupt,
}) {
  final List<String> characters = <String>[];
  int cursor = 0;
  redraw(characters, cursor);
  while (true) {
    final TermEvent event = readEvent();
    switch (event.kind) {
      case TermEventKind.escape:
        throw const PromptBackNavigation();
      case TermEventKind.ctrlC:
        onInterrupt();
      case TermEventKind.enter:
        return characters.join();
      case TermEventKind.char:
        for (final int rune in event.char.runes) {
          final String glyph = String.fromCharCode(rune);
          if (cursor > 0 && runeColumns(rune) == 0) {
            characters[cursor - 1] += glyph;
          } else {
            characters.insert(cursor++, glyph);
          }
        }
      case TermEventKind.backspace:
        if (event.alt) {
          final int start = _wordStart(characters, cursor);
          characters.removeRange(start, cursor);
          cursor = start;
        } else if (cursor > 0) {
          characters.removeAt(--cursor);
        }
      case TermEventKind.delete:
        if (cursor < characters.length) characters.removeAt(cursor);
      case TermEventKind.arrowLeft:
        if (event.alt) {
          cursor = _wordStart(characters, cursor);
        } else if (cursor > 0) {
          cursor--;
        }
      case TermEventKind.arrowRight:
        if (event.alt) {
          cursor = _wordEnd(characters, cursor);
        } else if (cursor < characters.length) {
          cursor++;
        }
      case TermEventKind.home:
        cursor = 0;
      case TermEventKind.end:
        cursor = characters.length;
      default:
        continue;
    }
    redraw(characters, cursor);
  }
}

/// Readline words: runs of letters and digits.
final RegExp _wordCharacter = RegExp(r'^[\p{L}\p{N}]', unicode: true);

bool _isWord(String character) => _wordCharacter.hasMatch(character);

int _wordStart(List<String> characters, int cursor) {
  int index = cursor;
  while (index > 0 && !_isWord(characters[index - 1])) {
    index--;
  }
  while (index > 0 && _isWord(characters[index - 1])) {
    index--;
  }
  return index;
}

int _wordEnd(List<String> characters, int cursor) {
  int index = cursor;
  while (index < characters.length && !_isWord(characters[index])) {
    index++;
  }
  while (index < characters.length && _isWord(characters[index])) {
    index++;
  }
  return index;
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
