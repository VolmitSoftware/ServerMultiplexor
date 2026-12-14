import 'dart:io';

import '../terminal/ansi.dart';
import '../terminal/term_events.dart';
import '../terminal/term_io.dart';
import '../terminal/theme.dart';
import '../terminal/panel.dart';
import 'prompt_layer.dart';

part 'menu_layout.dart';

/// Thrown when the user backs out of a prompt with Escape.
class PromptBackNavigation implements Exception {
  const PromptBackNavigation();

  @override
  String toString() => 'Prompt cancelled with Escape';
}

/// Thrown when stdin stops being readable mid-prompt.
class PromptInputUnavailable implements Exception {
  PromptInputUnavailable(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One row in an interactive menu.
class MenuEntry<T> {
  const MenuEntry(
    this.label, {
    this.value,
    this.detail,
    this.badge,
    this.badgeColor,
    this.shortcut,
    this.labelColor,
    this.isSeparator = false,
  });

  /// A non-selectable divider line. With a [label], renders as a dim
  /// section heading; without, as a horizontal rule.
  const MenuEntry.separator([String label = ''])
    : this(label, isSeparator: true);

  final String label;
  final T? value;

  /// Dim supplemental text rendered after the label.
  final String? detail;

  /// Short colored state chip rendered between label and detail.
  final String? badge;
  final String? badgeColor;

  /// Single-character hotkey that activates this entry directly.
  final String? shortcut;

  /// ANSI code applied to the label (e.g. red for destructive actions).
  /// Also used, bolded, when the entry is selected.
  final String? labelColor;
  final bool isSeparator;

  bool get selectable => !isSeparator;
}

/// One live-refresh update from a menu's onTick callback.
class MenuTick<T> {
  const MenuTick(this.entries, {this.footer});

  /// Replacement entries; applied only when the entry count is unchanged
  /// (a structural change is picked up on the next full reload).
  final List<MenuEntry<T>> entries;

  /// Replacement footer; applied only when the menu was created with a
  /// footer, so the repaint row count stays stable. Null keeps the
  /// current footer.
  final String? footer;
}

/// Interactive menu with keyboard and mouse support.
///
/// Keys: arrows/wheel move, PageUp/PageDown move a screen, Enter activates,
/// Escape goes back, digits jump, shortcut letters activate their entry
/// directly, Shift+R clears and repaints. Mouse: a left click selects, and
/// releasing it on the selected entry activates.
///
/// A menu taller than the terminal shows a window of entries around the
/// selection with "more" markers at the cut edges. Keys typed before the menu
/// opened (the rest of a multi-line paste) are discarded unless
/// [discardPendingInput] is false.
Future<T> menuSelect<T>(
  String title,
  List<MenuEntry<T>> entries, {
  int initialIndex = 0,
  bool echoSelection = true,
  String? hint,
  String? footer,
  Future<MenuTick<T>> Function()? onTick,
  Duration tickInterval = const Duration(seconds: 1),
  T? Function(String rawChar, MenuEntry<T> highlighted)? onActionKey,
  bool discardPendingInput = true,
}) async {
  final List<int> selectable = <int>[
    for (int i = 0; i < entries.length; i++)
      if (entries[i].selectable) i,
  ];
  if (selectable.isEmpty) {
    throw StateError('Menu "$title" requires at least one selectable entry.');
  }

  final TermIo io = TermIo.instance;
  if (!io.hasTerminal) {
    return _menuLineFallback(title, entries, selectable);
  }

  int selected = selectable.contains(initialIndex)
      ? initialIndex
      : selectable.first;

  final dialog = PromptLayer.current?.dialog();
  final hintText = hint ?? 'Enter  Select     Esc  Back';
  String? currentFooter = footer;
  // Two border rows carry the title and the hint; a footer, when the menu has
  // one, is a content row just above the bottom border.
  final int tailLines = footer == null ? 2 : 3;

  /// The entries the last draw showed, and where the next one scrolls from.
  /// Null until the first draw, which centers the selection.
  MenuWindow shownWindow = MenuWindow.all(entries.length);
  int itemHeight = 1;
  int menuWidth = 0;
  int? windowStart;

  /// Rows the last draw wrote, which is what [clear] has to erase.
  int drawnHeight = 0;

  /// Screen row the frame's first line currently occupies. Null while the
  /// terminal has not answered a cursor-position query, in which case repaints
  /// fall back to relative cursor moves.
  int? frameTop;

  /// Where the last draw parked the cursor: column 1 of the frame's last row.
  /// Any other position means something else wrote to the terminal since, so
  /// the frame is no longer where it was drawn.
  int? restingRow;
  bool cursorReportsWork = true;

  // Terminal geometry the current frame was drawn for. A resize reflows every
  // row the terminal is holding, so nothing on screen can be trusted and the
  // frame is redrawn on a cleared screen.
  int lastColumns = io.terminalColumns;
  int lastLines = io.terminalLines;

  /// Writes [rows] downward from the cursor's current row and leaves the cursor
  /// on the last one. There is deliberately no trailing newline: a newline on
  /// the bottom screen row scrolls the terminal, which would move the frame out
  /// from under the next repaint.
  void writeRowsFromCursor(List<String> rows) {
    final StringBuffer out = StringBuffer();
    for (int i = 0; i < rows.length; i++) {
      if (i > 0) {
        out.write('\n');
      }
      out.write('\r${Ansi.eraseLine}${rows[i]}');
    }
    stdout.write(out.toString());
  }

  /// Cursor position, or null once the terminal has proven it does not report
  /// one (queries are not retried after that).
  TermCursor? queryCursor() {
    if (!cursorReportsWork) {
      return null;
    }
    final TermCursor? at = io.cursorPosition();
    if (at == null) {
      cursorReportsWork = false;
    }
    return at;
  }

  void draw({required bool repaint}) {
    final int columns = io.terminalColumns;
    final int lines = io.terminalLines;
    final notes = dialog?.notes(columns) ?? const <String>[];
    final padding =
        dialog != null && lines >= entries.length + notes.length + tailLines + 6
        ? 1
        : 0;
    final extra = dialog == null ? 0 : notes.length + 2 * padding + 2;
    final int slots = lines - tailLines - extra;
    itemHeight = menuItemHeight(entries.length, selectable.length, slots);
    final MenuWindow window = menuWindow(
      entryCount: entries.length,
      slots: slots,
      selected: selected,
      previousStart: windowStart ?? selected - slots ~/ 2,
      firstSelectable: selectable.first,
      lastSelectable: selectable.last,
    );
    windowStart = window.start;
    shownWindow = window;
    final List<String> rows = renderMenuRows<T>(
      entries,
      selected: selected,
      title: title,
      hint: hintText,
      footer: currentFooter,
      columns: dialog == null ? columns : (columns - 3).clamp(1, columns),
      theme: MonitorTheme.cached,
      modalNotes: dialog == null ? null : notes,
      padding: padding,
      window: window,
      itemHeight: itemHeight,
    );
    menuWidth = Ansi.visibleLength(rows.first);
    final int previousHeight = drawnHeight;
    drawnHeight = rows.length;
    final bool resized = columns != lastColumns || lines != lastLines;
    lastColumns = columns;
    lastLines = lines;

    if (dialog != null) {
      dialog.draw(rows, force: !repaint || resized);
      frameTop = dialog.top + 1 + notes.length + padding;
      return;
    }

    // Parking the cursor at column 1 of the last row makes the resting position
    // exact: it does not depend on how wide the terminal renders the glyphs in
    // that row, so a position that differs on the next query really does mean
    // foreign output landed in the frame.
    void park(int top) {
      final int lastRow = top + rows.length - 1;
      frameTop = top;
      restingRow = lastRow;
      stdout.write('\x1B[$lastRow;1H');
    }

    if (!repaint) {
      writeRowsFromCursor(rows);
      final TermCursor? at = queryCursor();
      if (at == null) {
        frameTop = null;
        restingRow = null;
        return;
      }
      park(at.row - rows.length + 1);
      return;
    }

    // Re-measure on every repaint. The cursor is the only record of where the
    // frame actually sits, so anything that wrote to the terminal in between —
    // subprocess output, an error trace, a scroll, a resize — is absorbed here
    // instead of smearing stale copies of the frame down the screen.
    final TermCursor? at = queryCursor();
    if (at == null) {
      // Relative fallback: climb to the old frame's top, draw over it, and
      // blank whatever of a taller old frame is left below.
      if (previousHeight > 1) {
        stdout.write('\x1B[${previousHeight - 1}A');
      }
      writeRowsFromCursor(rows);
      final int leftover = previousHeight - rows.length;
      if (leftover > 0) {
        stdout.write('${'\n\r${Ansi.eraseLine}' * leftover}\x1B[${leftover}A');
      }
      return;
    }
    final bool displaced = resized || at.row != restingRow || at.col != 1;
    final int top = clampFrameTop(
      desiredTop: at.row - rows.length + 1,
      frameHeight: rows.length,
      terminalLines: lines,
    );
    final StringBuffer out = StringBuffer();
    if (resized) {
      out.write(Ansi.eraseScreen);
    } else {
      final int bandTop = staleBandTop(
        top: top,
        previousTop: frameTop,
        frameHeight: rows.length,
        displaced: displaced,
        cursorAtBottom: at.row >= lines,
      );
      final int bandBottom = staleBandBottom(
        top: top,
        previousTop: frameTop,
        frameHeight: rows.length,
        terminalLines: lines,
        displaced: displaced,
      );
      for (int row = bandTop; row < top; row++) {
        out.write('\x1B[$row;1H${Ansi.eraseLine}');
      }
      for (int row = top + rows.length; row <= bandBottom; row++) {
        out.write('\x1B[$row;1H${Ansi.eraseLine}');
      }
    }
    for (int i = 0; i < rows.length; i++) {
      out.write('\x1B[${top + i};1H${Ansi.eraseLine}${rows[i]}');
    }
    stdout.write(out.toString());
    park(top);
  }

  /// Erases the frame, leaving the cursor on the row its top border occupied
  /// so the caller can print its own line in the menu's place.
  void clear() {
    if (dialog != null) {
      dialog.close();
      return;
    }
    final int? top = frameTop;
    if (top == null) {
      final ({int up, int erase, int back}) moves = menuClearMoves(
        frameHeight: drawnHeight,
      );
      stdout.write('\r\x1B[${moves.up}A');
      for (int i = 0; i < moves.erase; i++) {
        stdout.write('\r${Ansi.eraseLine}\x1B[1B');
      }
      stdout.write('\x1B[${moves.back}A');
      return;
    }
    final ({int top, int bottom}) band = menuClearBand(
      top: top,
      frameHeight: drawnHeight,
    );
    final StringBuffer out = StringBuffer();
    for (int row = band.top; row <= band.bottom; row++) {
      out.write('\x1B[$row;1H${Ansi.eraseLine}');
    }
    out.write('\x1B[${band.top};1H');
    stdout.write(out.toString());
  }

  void moveSelection(int delta) {
    final int position = selectable.indexOf(selected);
    final int next = (position + delta + selectable.length) % selectable.length;
    selected = selectable[next];
  }

  /// Moves a screenful, keeping one entry of overlap, without wrapping.
  void movePage(int direction) {
    final int visible = shownWindow.end - shownWindow.start;
    final int target = selected + direction * (visible > 2 ? visible - 1 : 1);
    selected = direction > 0
        ? selectable.firstWhere(
            (int index) => index >= target,
            orElse: () => selectable.last,
          )
        : selectable.lastWhere(
            (int index) => index <= target,
            orElse: () => selectable.first,
          );
  }

  // No prompt line above the frame: the title is inlaid in the box's top
  // border, which — unlike a line printed once — is redrawn with every
  // repaint and so survives interleaved subprocess output.
  io.setRawMode(true);
  if (discardPendingInput) {
    io.drainInput();
  }
  io.hideCursor();
  io.enableMouse();
  try {
    draw(repaint: false);

    /// Entry under a mouse click, using the row the last draw measured. Null
    /// when the terminal does not report the cursor, or when the click missed
    /// the entries — the borders and the footer are not clickable.
    int? entryAt(TermEvent event) {
      final int? first = frameTop;
      final column = event.col - (dialog?.left ?? 0);
      if (first == null || column < 1 || column > menuWidth) {
        return null;
      }
      final int? index = menuEntryAtRow(
        row: event.row,
        frameTop: first,
        window: shownWindow,
        entries: entries,
        itemHeight: itemHeight,
      );
      if (index == null) {
        return null;
      }
      return entries[index].selectable ? index : null;
    }

    T finishWith(T value, String label) {
      clear();
      io.disableMouse();
      io.showCursor();
      // Leave raw mode before printing: with OPOST off, "\n" does not
      // return the carriage and the next line starts mid-column.
      io.setRawMode(false);
      if (echoSelection) {
        stdout.writeln(
          renderPromptResult(
            prompt: title,
            value: label,
            theme: MonitorTheme.cached,
          ),
        );
      }
      return value;
    }

    T finish(int index) =>
        finishWith(entries[index].value as T, entries[index].label);

    // Idle reads wake up this often to notice a resize, so the window is
    // refitted without waiting for a key.
    const Duration resizePoll = Duration(milliseconds: 250);
    final Duration wait = onTick != null && tickInterval < resizePoll
        ? tickInterval
        : resizePoll;
    final Stopwatch sinceTick = Stopwatch()..start();

    /// A left press seen by this menu. A release without one (the tail of a
    /// click that opened the menu, or another button) activates nothing.
    int? pressedEntry;
    bool outsidePress = false;

    while (true) {
      TermEvent? event;
      try {
        event = io.readEventTimeout(wait);
      } on TermInputUnavailable {
        throw PromptInputUnavailable(
          'stdin is not readable while waiting for "$title"',
        );
      }

      if (event == null) {
        if (io.terminalColumns != lastColumns ||
            io.terminalLines != lastLines) {
          draw(repaint: true);
        }
        if (onTick == null || sinceTick.elapsed < tickInterval) {
          continue;
        }
        sinceTick.reset();
        // Refresh entries/footer and redraw in place. The refresh must
        // preserve the row count so the repaint cursor math stays correct;
        // a structural change is picked up on the next full reload instead.
        MenuTick<T>? update;
        try {
          update = await onTick();
        } catch (_) {
          update = null;
        }
        if (update == null) {
          continue;
        }
        bool changed = false;
        if (update.entries.length == entries.length) {
          // Column alignment is recomputed per draw, so badges that grow or
          // shrink between ticks stay aligned.
          entries = update.entries;
          changed = true;
        }
        if (footer != null && update.footer != null) {
          currentFooter = update.footer;
          changed = true;
        }
        if (changed) {
          // Re-assert mouse tracking with the repaint: programs sharing the
          // tty (tmux console attach/detach) can reset it behind our back,
          // and the enable sequence is idempotent. Self-heals within one
          // tick instead of leaving the menu click-dead.
          io.enableMouse();
          draw(repaint: true);
        }
        continue;
      }

      if (dialog != null &&
          (io.terminalColumns != lastColumns ||
              io.terminalLines != lastLines)) {
        pressedEntry = null;
        outsidePress = false;
        draw(repaint: true);
      }
      if (dialog?.needsResize == true &&
          event.kind != TermEventKind.escape &&
          event.kind != TermEventKind.ctrlC) {
        continue;
      }
      switch (event.kind) {
        case TermEventKind.arrowUp:
        case TermEventKind.wheelUp:
          moveSelection(-1);
          draw(repaint: true);
          break;
        case TermEventKind.arrowDown:
        case TermEventKind.wheelDown:
          moveSelection(1);
          draw(repaint: true);
          break;
        case TermEventKind.pageUp:
          movePage(-1);
          draw(repaint: true);
          break;
        case TermEventKind.pageDown:
          movePage(1);
          draw(repaint: true);
          break;
        case TermEventKind.home:
          selected = selectable.first;
          draw(repaint: true);
          break;
        case TermEventKind.end:
          selected = selectable.last;
          draw(repaint: true);
          break;
        case TermEventKind.enter:
          return finish(selected);
        case TermEventKind.escape:
          clear();
          io.disableMouse();
          io.showCursor();
          io.setRawMode(false);
          throw const PromptBackNavigation();
        case TermEventKind.ctrlC:
          TermIo.instance.restoreTerminal();
          stdout.writeln();
          exit(130);
        case TermEventKind.mouseDown:
          if (event.button != 0) {
            break;
          }
          outsidePress = dialog?.outside(event.row, event.col) ?? false;
          final int? index = pressedEntry = entryAt(event);
          if (index != null && index != selected) {
            selected = index;
            draw(repaint: true);
          }
          break;
        case TermEventKind.mouseUp:
          if (event.button == 0 &&
              outsidePress &&
              (dialog?.outside(event.row, event.col) ?? false)) {
            throw const PromptBackNavigation();
          }
          outsidePress = false;
          final int? pressed = pressedEntry;
          pressedEntry = null;
          final int? index = entryAt(event);
          if (event.button == 0 &&
              index != null &&
              index == pressed &&
              index == selected) {
            return finish(index);
          }
          break;
        case TermEventKind.char:
          if (event.char == 'R') {
            // Rebuild from a known cursor origin before callbacks or
            // case-insensitive shortcuts can treat this as an action.
            stdout.write('${Ansi.eraseScreen}\x1B[H');
            frameTop = null;
            restingRow = null;
            lastColumns = io.terminalColumns;
            lastLines = io.terminalLines;
            io.hideCursor();
            io.enableMouse();
            draw(repaint: false);
            break;
          }
          if (onActionKey != null) {
            final T? actionValue = onActionKey(event.char, entries[selected]);
            if (actionValue != null) {
              return finishWith(actionValue, entries[selected].label);
            }
          }
          final String char = event.char.toLowerCase();
          final int digit = int.tryParse(char) ?? -1;
          if (digit >= 1 && digit <= selectable.length) {
            selected = selectable[digit - 1];
            draw(repaint: true);
            break;
          }
          for (final int i in selectable) {
            if (entries[i].shortcut?.toLowerCase() == char) {
              return finish(i);
            }
          }
          break;
        default:
          break;
      }
    }
  } finally {
    dialog?.close();
    io.disableMouse();
    io.showCursor();
    io.setRawMode(false);
  }
}

Future<T> _menuLineFallback<T>(
  String title,
  List<MenuEntry<T>> entries,
  List<int> selectable,
) async {
  stdout.writeln('? $title');
  for (int position = 0; position < selectable.length; position++) {
    final MenuEntry<T> entry = entries[selectable[position]];
    final String detail = entry.detail == null ? '' : '  (${entry.detail})';
    final String badge = entry.badge == null ? '' : ' [${entry.badge}]';
    stdout.writeln('  ${position + 1}) ${entry.label}$badge$detail');
  }
  stdout.write('Select [1]: ');
  String? raw;
  try {
    raw = stdin.readLineSync();
  } catch (_) {
    raw = null;
  }
  if (raw == null) {
    throw PromptInputUnavailable(
      'stdin is not readable while waiting for "$title"',
    );
  }
  final String trimmed = raw.trim().toLowerCase();
  if (trimmed == 'esc' || trimmed == 'escape' || trimmed == 'b') {
    throw const PromptBackNavigation();
  }
  for (final int index in selectable) {
    if (entries[index].shortcut?.toLowerCase() == trimmed) {
      return entries[index].value as T;
    }
  }
  final int numeric = int.tryParse(trimmed) ?? 1;
  final int position = numeric >= 1 && numeric <= selectable.length
      ? numeric - 1
      : 0;
  return entries[selectable[position]].value as T;
}
