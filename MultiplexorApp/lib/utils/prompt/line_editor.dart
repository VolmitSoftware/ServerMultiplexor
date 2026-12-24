import '../terminal/char_width.dart';
import '../terminal/term_events.dart';

/// One editable line of text and its caret.
///
/// Each entry of [characters] is one on-screen character: a combining mark
/// is kept with the character it decorates, so the caret never lands between
/// them.
class LineEditor {
  final List<String> characters = <String>[];
  int cursor = 0;

  String get text => characters.join();

  void set(String text) {
    clear();
    insert(text);
  }

  void insert(String text) {
    for (final int rune in text.runes) {
      final String glyph = String.fromCharCode(rune);
      if (cursor > 0 && runeColumns(rune) == 0) {
        characters[cursor - 1] += glyph;
      } else {
        characters.insert(cursor++, glyph);
      }
    }
  }

  void clear() {
    characters.clear();
    cursor = 0;
  }

  /// Applies an editing key and returns whether [event] was one. Alt+Left
  /// and Alt+Right move by word and Alt+Backspace deletes one.
  bool handle(TermEvent event) {
    switch (event.kind) {
      case TermEventKind.char:
        insert(event.char);
      case TermEventKind.backspace:
        if (event.alt) {
          final int start = _wordStart();
          characters.removeRange(start, cursor);
          cursor = start;
        } else if (cursor > 0) {
          characters.removeAt(--cursor);
        }
      case TermEventKind.delete:
        if (cursor < characters.length) characters.removeAt(cursor);
      case TermEventKind.arrowLeft:
        if (event.alt) {
          cursor = _wordStart();
        } else if (cursor > 0) {
          cursor--;
        }
      case TermEventKind.arrowRight:
        if (event.alt) {
          cursor = _wordEnd();
        } else if (cursor < characters.length) {
          cursor++;
        }
      case TermEventKind.home:
        cursor = 0;
      case TermEventKind.end:
        cursor = characters.length;
      default:
        return false;
    }
    return true;
  }

  /// Readline words: runs of letters and digits.
  static final RegExp _wordCharacter = RegExp(r'^[\p{L}\p{N}]', unicode: true);

  static bool _isWord(String character) => _wordCharacter.hasMatch(character);

  int _wordStart() {
    int index = cursor;
    while (index > 0 && !_isWord(characters[index - 1])) {
      index--;
    }
    while (index > 0 && _isWord(characters[index - 1])) {
      index--;
    }
    return index;
  }

  int _wordEnd() {
    int index = cursor;
    while (index < characters.length && !_isWord(characters[index])) {
      index++;
    }
    while (index < characters.length && _isWord(characters[index])) {
      index++;
    }
    return index;
  }
}
