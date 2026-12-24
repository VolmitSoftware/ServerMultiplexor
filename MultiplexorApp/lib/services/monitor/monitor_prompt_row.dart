/// Draws the prompt line and the list of suggestions above it.
library;

import '../../utils/prompt/line_input.dart';
import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/button.dart';
import '../../utils/terminal/term_events.dart';
import '../../utils/terminal/theme.dart';
import 'monitor_console_pane.dart';
import 'monitor_hitbox.dart';
import 'monitor_prompt.dart';
import 'monitor_slash.dart';

/// What the keys do while something takes the typing, null while nothing
/// does. [leave] is what Escape does in a [console].
List<KeyHint>? promptHints({
  required MonitorPrompt? prompt,
  required ConsolePane? console,
  required String leave,
  required MonitorGlyphs glyphs,
}) {
  final String arrows = glyphs.isAscii ? 'Up/Down' : '↑ ↓';
  final String enter = glyphs.isAscii ? 'Enter' : '↵';
  final String escape = keyHitId(TermEventKind.escape);
  final String run = keyHitId(TermEventKind.enter);
  return switch (prompt?.mode) {
    PromptMode.slash => <KeyHint>[
      ('Esc', 'Close', escape),
      (enter, 'Run', run),
      if (prompt!.suggestions.isNotEmpty) ...<KeyHint>[
        ('Tab', 'Complete', keyHitId(TermEventKind.tab)),
        (arrows, 'Choose', ''),
      ],
    ],
    PromptMode.filter => <KeyHint>[
      ('Esc', 'Clear', escape),
      (enter, 'Done', run),
      (arrows, 'Move', ''),
    ],
    PromptMode.find => <KeyHint>[
      ('Esc', 'Done', escape),
      (enter, 'Next match', run),
      ('PgUp', 'Scroll', keyHitId(TermEventKind.pageUp)),
      if (console != null) zoomHint(console),
    ],
    _ when console != null && console.focused => <KeyHint>[
      ('Esc', leave, escape),
      ...consoleHints(console, glyphs),
    ],
    _ => null,
  };
}

/// The prompt with its caret, at most [width] columns. [label] names what is
/// typed into when that is not the server on screen.
String renderPromptLine({
  required MonitorPrompt prompt,
  required MonitorTheme theme,
  required int width,
  String label = '',
}) {
  final String lead = theme.glyphs.isAscii ? '> ' : '❯ ';
  final String name = switch (prompt.mode) {
    PromptMode.find => 'Find ',
    PromptMode.filter => 'Filter ',
    _ => label.isEmpty ? '' : '$label ',
  };
  final String head =
      theme.paint(name, theme.muted) +
      theme.paint(lead, '${theme.bold}${theme.accent}');
  final int room = width - Ansi.visibleLength(head);
  if (room < 4) return Ansi.clipVisible(head, width);
  final ({String text, int back}) field = promptFieldView(
    prompt.editor.characters,
    cursor: prompt.editor.cursor,
    width: room,
  );
  final int caret = Ansi.visibleLength(field.text) - field.back;
  final String before = Ansi.clipVisible(field.text, caret);
  final String after = Ansi.skipPlainColumns(field.text, caret);
  final String ghost = field.back == 0 ? prompt.ghost : '';
  final String under = after.isNotEmpty
      ? _firstCharacter(after)
      : ghost.isNotEmpty
      ? _firstCharacter(ghost)
      : ' ';
  final bool plain = theme.depth == ColorDepth.none;
  final String rest = after.isNotEmpty
      ? theme.paint(after.substring(under.length), theme.textStrong)
      : ghost.isNotEmpty
      ? theme.paint(ghost.substring(under.length), theme.faint)
      : '';
  return Ansi.clipVisible(
    head +
        theme.paint(before, theme.textStrong) +
        (plain ? '_' : '${Ansi.inverse}$under${Ansi.reset}') +
        (plain && after.isEmpty ? '' : rest),
    width,
  );
}

String _firstCharacter(String text) => String.fromCharCode(text.runes.first);

/// Rows for the suggestions, the marked one last in view if the list is
/// longer than [height]. The first item's position is returned with them.
({List<String> rows, List<String> backgrounds, int first}) renderSuggestions({
  required MonitorPrompt prompt,
  required MonitorTheme theme,
  required int width,
  required int height,
  int? hot,
}) {
  final List<SlashSuggestion> items = prompt.suggestions;
  final int count = items.length < height ? items.length : height;
  final int first = (prompt.suggestion - count + 1).clamp(
    0,
    items.length - count,
  );
  int labelWidth = 0;
  for (final SlashSuggestion item in items) {
    final int size = Ansi.visibleLength(item.label);
    if (size > labelWidth) labelWidth = size;
  }
  labelWidth = (labelWidth + 3).clamp(0, width * 2 ~/ 3);
  final List<String> rows = <String>[];
  final List<String> backgrounds = <String>[];
  for (int index = first; index < first + count; index++) {
    final SlashSuggestion item = items[index];
    final bool marked = index == prompt.suggestion;
    final String marker = marked ? '${theme.glyphs.selector} ' : '  ';
    rows.add(
      theme.paint(marker, theme.accent) +
          theme.paint(
            Ansi.padVisible(
              Ansi.ellipsize(item.label, labelWidth, theme.glyphs.ellipsis),
              labelWidth,
            ),
            marked
                ? '${theme.bold}${theme.textStrong}'
                : hot == index
                ? theme.accent
                : theme.text,
          ) +
          theme.paint(item.detail, theme.muted),
    );
    backgrounds.add(marked ? theme.selectionBar : theme.panel);
  }
  return (rows: rows, backgrounds: backgrounds, first: first);
}

/// Draws the suggestions over the rows above [bottom], where the prompt is,
/// and returns the first row they cover.
int overlaySuggestions({
  required List<String> rows,
  required List<MonitorHitbox> hitboxes,
  required MonitorPrompt? prompt,
  required int bottom,
  required int inset,
  required int columns,
  required MonitorTheme theme,
  String? hot,
}) {
  if (prompt == null || prompt.suggestions.isEmpty) return bottom;
  final int width = columns - 2 * inset;
  final ({List<String> rows, List<String> backgrounds, int first}) list =
      renderSuggestions(
        prompt: prompt,
        theme: theme,
        width: width,
        height: (bottom ~/ 2).clamp(1, 10),
        hot: hot != null && hot.startsWith(suggestionHitPrefix)
            ? int.tryParse(hot.substring(suggestionHitPrefix.length))
            : null,
      );
  final int top = bottom - list.rows.length;
  hitboxes.removeWhere(
    (MonitorHitbox box) =>
        box.top >= top - 1 && box.top + box.height <= bottom ||
        box.kind == MonitorHitKind.console,
  );
  final String pad = ' ' * inset;
  if (top > 0) {
    rows[top - 1] = theme.surface(
      pad + theme.paint(theme.glyphs.frameH * width, theme.divider) + pad,
      theme.canvas,
    );
  }
  for (final (int index, String row) in list.rows.indexed) {
    rows[top + index] = theme.surface(
      pad + Ansi.padVisible(Ansi.clipVisible(row, width), width) + pad,
      list.backgrounds[index],
    );
    hitboxes.add(
      MonitorHitbox(
        id: '$suggestionHitPrefix${list.first + index}',
        row: top + index,
        colStart: inset,
        colEnd: columns - inset,
        kind: MonitorHitKind.button,
      ),
    );
  }
  return top - 1;
}

/// [frame] with an open prompt over its last row, for layouts that have no
/// row of their own for it.
MonitorFrame overlayPrompt(
  MonitorFrame frame, {
  required MonitorPrompt? prompt,
  required String label,
  required String? notice,
  required int columns,
  required MonitorTheme theme,
  String? hoveredId,
  int below = 0,
}) {
  if (prompt == null || !prompt.active || frame.rows.length < 2) return frame;
  final List<String> rows = <String>[...frame.rows];
  final List<MonitorHitbox> hitboxes = <MonitorHitbox>[...frame.hitboxes];
  final int bottom = rows.length - 1 - below;
  final int inset = columns >= 40 ? 2 : 0;
  final int width = columns - 2 * inset;
  final String aside = notice == null
      ? ''
      : '  ${Ansi.ellipsize(notice, width ~/ 3, theme.glyphs.ellipsis)}';
  final int room = width - Ansi.visibleLength(aside);
  rows[bottom] = theme.surface(
    ' ' * inset +
        Ansi.padVisible(
          renderPromptLine(
            prompt: prompt,
            theme: theme,
            width: room,
            label: label,
          ),
          room,
        ) +
        theme.paint(aside, theme.accent) +
        ' ' * inset,
    theme.canvas,
  );
  hitboxes.removeWhere(
    (MonitorHitbox box) => box.top <= bottom && box.top + box.height > bottom,
  );
  overlaySuggestions(
    rows: rows,
    hitboxes: hitboxes,
    prompt: prompt,
    bottom: bottom,
    inset: inset,
    columns: columns,
    theme: theme,
    hot: hoveredId,
  );
  return MonitorFrame(rows: rows, hitboxes: hitboxes);
}
