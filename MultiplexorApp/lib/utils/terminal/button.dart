/// Buttons for the full-screen views: one-row chips, three-row dialog
/// buttons, and the layouts that place them and report where each one landed.
///
/// Everything in this library is pure: no clock reads, no IO, no mutation.
library;

import 'ansi.dart';
import 'theme.dart';

/// The interaction state of a single button chip.
enum ButtonState { normal, hover, pressed, disabled }

/// A button's identity and behavior, independent of layout or interaction
/// state: what it is, not where it sits or how it currently looks.
class ButtonSpec {
  const ButtonSpec({
    required this.id,
    required this.label,
    this.shortcut,
    this.danger = false,
    this.enabled = true,
    this.menu = false,
    this.on,
  });

  final String id;
  final String label;
  final String? shortcut;
  final bool danger;
  final bool enabled;

  /// Opens a dropdown.
  final bool menu;

  /// The state of a toggle, null for a plain button.
  final bool? on;
}

/// Columns [button] takes as a chip.
int chipWidth(
  ButtonSpec button,
  MonitorTheme theme, {
  bool showShortcut = true,
}) => Ansi.visibleLength(_chipText(button, theme, showShortcut)) + 2;

/// The label of [button] with its toggle mark and dropdown arrow.
String buttonLabel(ButtonSpec button, MonitorTheme theme) {
  final MonitorGlyphs glyphs = theme.glyphs;
  final bool? on = button.on;
  return '${on == null ? '' : '${on ? glyphs.bulletOn : glyphs.bulletOff} '}'
      '${button.label}${button.menu ? ' ${glyphs.dropdown}' : ''}';
}

String _chipText(ButtonSpec button, MonitorTheme theme, bool showShortcut) =>
    '${showShortcut && button.shortcut != null ? '${button.shortcut} ' : ''}'
    '${buttonLabel(button, theme)}';

/// Renders [button] as a one-row chip: a filled ` key Label ` block, or
/// `[key Label]` in a theme without background fills. Both take the same
/// columns.
String renderChip(
  ButtonSpec button,
  MonitorTheme theme, {
  ButtonState state = ButtonState.normal,
  bool primary = false,
  bool showShortcut = true,
}) {
  final String text = _chipText(button, theme, showShortcut);
  final bool filled = theme.alternateRow.isNotEmpty;
  final String open = filled ? ' ' : '[';
  final String close = filled ? ' ' : ']';
  if (state == ButtonState.disabled) {
    final String chip = theme.paint('$open$text$close', theme.faint);
    return filled ? theme.surface(chip, theme.alternateRow) : chip;
  }
  if (state == ButtonState.pressed ||
      primary && filled && state == ButtonState.normal) {
    return theme.paint(
      '$open$text$close',
      '${theme.bold}${theme.primaryButton}',
    );
  }
  final bool hot = state == ButtonState.hover;
  final String key = showShortcut && button.shortcut != null
      ? theme.paint('${button.shortcut} ', '${theme.bold}${theme.accent}')
      : '';
  final String ink = button.danger
      ? theme.danger
      : hot || primary
      ? theme.textStrong
      : button.on == true
      ? theme.accent
      : theme.text;
  final String label = theme.paint(
    buttonLabel(button, theme),
    hot || primary ? '${theme.bold}$ink' : ink,
  );
  final String chip =
      '${theme.paint(open, theme.frame)}$key$label'
      '${theme.paint(close, theme.frame)}';
  return hot
      ? theme.surface(chip, theme.selectionBar)
      : theme.surface(chip, theme.alternateRow);
}

/// Where one placed chip landed within a [ButtonRowRender.row]: half-open
/// column range `[colStart, colEnd)`, 0-based within the row.
class ButtonSpan {
  const ButtonSpan({
    required this.id,
    required this.colStart,
    required this.colEnd,
  });

  final String id;
  final int colStart;
  final int colEnd;
}

/// A row of placed buttons: the rendered [row] text and a [ButtonSpan] for
/// every clickable one within it.
class ButtonRowRender {
  const ButtonRowRender({required this.row, required this.spans});

  final String row;
  final List<ButtonSpan> spans;
}

/// The interaction state [button] renders in, given the currently hovered
/// and pressed ids. A disabled button is always disabled, regardless of
/// [hoveredId]/[pressedId]; otherwise a press wins over a hover on the same
/// id.
ButtonState buttonStateFor(
  ButtonSpec button,
  String? hoveredId,
  String? pressedId,
) {
  if (!button.enabled) {
    return ButtonState.disabled;
  }
  if (pressedId == button.id) {
    return ButtonState.pressed;
  }
  if (hoveredId == button.id) {
    return ButtonState.hover;
  }
  return ButtonState.normal;
}

/// Lays [buttons] out left to right as chips, in a row no wider than
/// [width]. When they do not all fit, the shortcuts go first, then whole
/// chips from the end. A disabled chip gets no [ButtonSpan].
ButtonRowRender layoutChips({
  required List<ButtonSpec> buttons,
  required int width,
  required MonitorTheme theme,
  String? hoveredId,
  String? pressedId,
  String? primaryId,
  bool showShortcuts = true,
  int gap = 1,
}) {
  int total(bool keys) => buttons.fold(
    -gap,
    (int sum, ButtonSpec button) =>
        sum + gap + chipWidth(button, theme, showShortcut: keys),
  );
  final bool keys = showShortcuts && total(true) <= width;
  final StringBuffer buffer = StringBuffer();
  final List<ButtonSpan> spans = <ButtonSpan>[];
  int cursor = 0;
  for (final ButtonSpec button in buttons) {
    final int start = cursor == 0 ? 0 : cursor + gap;
    final int end = start + chipWidth(button, theme, showShortcut: keys);
    if (end > width) break;
    buffer
      ..write(' ' * (start - cursor))
      ..write(
        renderChip(
          button,
          theme,
          state: buttonStateFor(button, hoveredId, pressedId),
          primary: button.id == primaryId,
          showShortcut: keys,
        ),
      );
    if (button.enabled) {
      spans.add(ButtonSpan(id: button.id, colStart: start, colEnd: end));
    }
    cursor = end;
  }
  return ButtonRowRender(row: buffer.toString(), spans: spans);
}

/// [layoutChips] in a row exactly [width] columns wide, [indent] in from the
/// left.
ButtonRowRender layoutButtonRow({
  required List<ButtonSpec> buttons,
  required int width,
  required MonitorTheme theme,
  String? hoveredId,
  String? pressedId,
  String? primaryId,
  bool showShortcuts = true,
  int gap = 1,
  int indent = 1,
}) {
  final int safeWidth = width < 0 ? 0 : width;
  final ButtonRowRender chips = layoutChips(
    buttons: buttons,
    width: safeWidth - indent,
    theme: theme,
    hoveredId: hoveredId,
    pressedId: pressedId,
    primaryId: primaryId,
    showShortcuts: showShortcuts,
    gap: gap,
  );
  return ButtonRowRender(
    row: Ansi.padVisible(
      Ansi.clipVisible('${' ' * indent}${chips.row}', safeWidth),
      safeWidth,
    ),
    spans: shiftSpans(chips.spans, indent),
  );
}

/// [spans] moved [columns] to the right.
List<ButtonSpan> shiftSpans(List<ButtonSpan> spans, int columns) =>
    <ButtonSpan>[
      for (final ButtonSpan span in spans)
        ButtonSpan(
          id: span.id,
          colStart: span.colStart + columns,
          colEnd: span.colEnd + columns,
        ),
    ];

/// A three-row dialog button. All three rows share the same hit area.
List<String> renderActionButton({
  required ButtonSpec button,
  required String key,
  required String text,
  required int width,
  required MonitorTheme theme,
  required bool primary,
  required bool active,
}) {
  final glyphs = theme.glyphs;
  final paint = theme.paint;
  final slot = width;
  if (slot < 3) return List.filled(3, ' ' * slot);
  final fill = primary && button.enabled && theme.primaryButton.isNotEmpty;
  final ink = !button.enabled
      ? theme.faint
      : button.danger
      ? theme.danger
      : active
      ? theme.accent
      : theme.frame;
  final useKey = key.isNotEmpty && key.length + text.length + 3 <= slot;
  final keyGap = key.length + text.length + 4 <= slot ? '  ' : ' ';
  final label =
      (useKey
          ? paint(
              '$key$keyGap',
              button.enabled ? '${theme.bold}${theme.accent}' : ink,
            )
          : '') +
      paint(text, !button.enabled || button.danger ? ink : theme.textStrong);
  final centered = Ansi.padVisible(
    Ansi.ellipsize(
      ' ' * ((slot - 2 - Ansi.visibleLength(label)) ~/ 2).clamp(0, slot) +
          label,
      slot - 2,
      glyphs.ellipsis,
    ),
    slot - 2,
  );
  final corners = glyphs.isAscii ? '++++' : '╭╮╰╯';
  final edge = glyphs.frameH * (slot - 2);
  final outline = [
    paint('${corners[0]}$edge${corners[1]}', ink),
    paint(glyphs.frameV, ink) + centered + paint(glyphs.frameV, ink),
    paint('${corners[2]}$edge${corners[3]}', ink),
  ];

  return List.generate(3, (j) {
    return fill
        ? paint(
            j == 1 ? ' ${Ansi.strip(centered)} ' : ' ' * slot,
            '${theme.bold}${active ? theme.selectionBar : theme.primaryButton}',
          )
        : active && button.enabled
        ? theme.surface(outline[j], theme.selectionBar)
        : outline[j];
  });
}

/// One answer to a question, three rows tall: filled while [marked], outlined
/// otherwise. A theme without colors points at the marked one instead.
List<String> renderChoiceButton({
  required String key,
  required String label,
  required int width,
  required MonitorTheme theme,
  required bool marked,
  bool danger = false,
}) {
  final bool fill = marked && theme.depth != ColorDepth.none;
  if (!fill || width < 3) {
    return renderActionButton(
      button: ButtonSpec(id: label, label: label, danger: danger),
      key: key,
      text: marked ? '${theme.glyphs.selector} $label' : label,
      width: width,
      theme: theme,
      primary: false,
      active: false,
    );
  }
  final String text = Ansi.clipVisible('$key  $label', width);
  final int lead = (width - Ansi.visibleLength(text)) ~/ 2;
  final String style =
      theme.bold +
      (danger ? '${theme.danger}${Ansi.inverse}' : theme.primaryButton);
  final String blank = theme.paint(' ' * width, style);
  return <String>[
    blank,
    theme.paint(Ansi.padVisible('${' ' * lead}$text', width), style),
    blank,
  ];
}

/// Shared disclosure for project branches and dashboard groups.
List<String> renderTreeToggle({
  required bool expanded,
  required bool pressed,
  required bool tall,
  required MonitorTheme theme,
}) {
  final ascii = theme.glyphs.isAscii;
  final sign = expanded ? (ascii ? '-' : '−') : '+';
  final rows = theme.panel.isEmpty
      ? [' $sign ']
      : !tall
      ? ['( $sign )']
      : ascii
      ? ['+---+', '| $sign |', '+---+']
      : ['╭───╮', '│ $sign │', '╰───╯'];
  return [
    for (final row in rows)
      theme.paint(
        row,
        pressed ? theme.primaryButton : '${theme.bold}${theme.accent}',
      ),
  ];
}

/// A key, what it does, and the id a click on it reports. No id, no click.
typedef KeyHint = (String key, String label, String id);

/// Lays [hints] out from column [indent] up to [width]. One that does not
/// fit is skipped, so a shorter one behind it still shows. [hotId] is under
/// the pointer.
ButtonRowRender layoutHints({
  required List<KeyHint> hints,
  required int width,
  required MonitorTheme theme,
  String? hotId,
  int indent = 2,
  int gap = 2,
}) {
  final int reach = gap > 1 && indent > 0 ? 1 : 0;
  final StringBuffer row = StringBuffer();
  final List<ButtonSpan> spans = <ButtonSpan>[];
  int written = 0;
  int start = indent;
  for (final (String key, String label, String id) in hints) {
    final int size = Ansi.visibleLength(key) + 1 + Ansi.visibleLength(label);
    if (start + size > width) continue;
    final bool hot = id.isNotEmpty && id == hotId;
    final String text =
        theme.paint(
          '$key ',
          '${theme.bold}${id.isEmpty ? theme.textStrong : theme.accent}',
        ) +
        theme.paint(
          label,
          hot ? '${theme.bold}${theme.textStrong}' : theme.muted,
        );
    final int edge = hot && theme.alternateRow.isNotEmpty ? reach : 0;
    final String pad = ' ' * edge;
    row
      ..write(' ' * (start - edge - written))
      ..write(hot ? theme.surface('$pad$text$pad', theme.selectionBar) : text);
    written = start + size + edge;
    if (id.isNotEmpty) {
      spans.add(
        ButtonSpan(
          id: id,
          colStart: start - reach,
          colEnd: start + size + reach,
        ),
      );
    }
    start += size + gap;
  }
  return ButtonRowRender(row: row.toString(), spans: spans);
}

/// As many keys and what they do as fit [width], dropped whole from the end.
String renderKeyHints(
  List<(String, String)> hints,
  int width,
  MonitorTheme theme, {
  String gap = ' ',
}) {
  final List<String> shown = <String>[
    for (final (String key, String name) in hints)
      theme.paint(key, '${theme.bold}${theme.textStrong}') +
          theme.paint(' $name', theme.muted),
  ];
  while (shown.length > 1 && Ansi.visibleLength(shown.join(gap)) > width) {
    shown.removeLast();
  }
  return shown.join(gap);
}
