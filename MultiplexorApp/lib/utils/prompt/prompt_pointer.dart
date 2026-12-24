import '../terminal/button.dart';
import '../terminal/term_events.dart';

/// A key a prompt answers to, shown as a chip that sends it when clicked.
typedef PromptKey = ({String key, String label, TermEvent event});

/// The chips of [keys], identified by their index.
List<ButtonSpec> promptChips(List<PromptKey> keys) => <ButtonSpec>[
  for (final (int index, PromptKey key) in keys.indexed)
    ButtonSpec(id: '$index', label: key.label, shortcut: key.key),
];

/// A clickable part of a drawn card: its [row] and columns count from the
/// card's top left corner, [end] exclusive.
typedef PromptArea<T> = ({T target, int row, int start, int end});

/// Which part of a drawn card the pointer is on, and which one it holds down.
class PromptPointer<T extends Object> {
  List<PromptArea<T>> areas = <PromptArea<T>>[];

  /// Screen cell of the card's top left corner, 0-based.
  int top = 0;
  int left = 0;

  T? hovered;
  T? pressed;

  T? at(TermEvent event) {
    final int row = event.row - 1 - top;
    final int column = event.col - 1 - left;
    for (final PromptArea<T> area in areas) {
      if (area.row == row && column >= area.start && column < area.end) {
        return area.target;
      }
    }
    return null;
  }

  /// Follows a mouse event and returns the part a left click just finished
  /// on: pressed and released over the same one.
  T? follow(TermEvent event) {
    switch (event.kind) {
      case TermEventKind.mouseMove:
        hovered = at(event);
      case TermEventKind.mouseDown when event.button == 0:
        hovered = pressed = at(event);
      case TermEventKind.mouseUp when event.button == 0:
        final T? held = pressed;
        pressed = null;
        hovered = at(event);
        if (held == hovered) return held;
      default:
        break;
    }
    return null;
  }
}
