part of 'menu.dart';

/// First screen row a frame of [frameHeight] rows may start on so that the
/// whole frame stays on screen. Repaints address rows absolutely, so a frame
/// that hangs off the bottom would otherwise scroll the terminal and move
/// itself out from under the next repaint.
///
/// A frame taller than the screen cannot fit at all; it is pinned to the top
/// and its tail is cut off rather than corrupting the rows above it.
int clampFrameTop({
  required int desiredTop,
  required int frameHeight,
  required int terminalLines,
}) {
  final int lastPossible = terminalLines - frameHeight + 1;
  final int top = desiredTop > lastPossible ? lastPossible : desiredTop;
  return top < 1 ? 1 : top;
}

/// First row to erase above a frame about to be redrawn at [top], so stale
/// copies of the frame's head do not pile up.
///
/// While nothing else writes to the terminal ([displaced] false) there is
/// nothing above the frame to clean. Foreign output either pushes the frame
/// down — the rows it vacated, `[previousTop, top)`, are stale — or, when the
/// cursor is already on the last screen row, scrolls the terminal, which slides
/// a partial copy of the frame above [top]. That copy can be up to
/// [frameHeight] rows tall, and the rows it scrolled over are gone regardless.
int staleBandTop({
  required int top,
  required int? previousTop,
  required int frameHeight,
  required bool displaced,
  required bool cursorAtBottom,
}) {
  if (displaced && cursorAtBottom) {
    final int band = top - frameHeight;
    return band < 1 ? 1 : band;
  }
  final int previous = previousTop ?? top;
  return previous < top ? previous : top;
}

/// Last row to erase below a frame about to be redrawn at [top]: when foreign
/// output moved the frame up, its previous copy left a tail below the new
/// position. Returns a row before `top + frameHeight` when there is nothing to
/// erase.
int staleBandBottom({
  required int top,
  required int? previousTop,
  required int frameHeight,
  required int terminalLines,
  required bool displaced,
}) {
  if (!displaced || previousTop == null || previousTop <= top) {
    return top + frameHeight - 1;
  }
  final int tail = previousTop + frameHeight - 1;
  return tail > terminalLines ? terminalLines : tail;
}

/// The run of entries a menu frame shows: entries `[start, end)`, below a
/// "more above" row and above a "more below" row when those are set.
class MenuWindow {
  const MenuWindow({
    required this.start,
    required this.end,
    this.moreAbove = false,
    this.moreBelow = false,
  });

  /// Every one of [entryCount] entries, nothing scrolled away.
  const MenuWindow.all(int entryCount) : this(start: 0, end: entryCount);

  final int start;
  final int end;
  final bool moreAbove;
  final bool moreBelow;

  /// Frame rows the window takes between the top border and the footer.
  int get rows => end - start + (moreAbove ? 1 : 0) + (moreBelow ? 1 : 0);
}

/// The window of a menu with [entryCount] entries that fits [slots] rows and
/// shows [selected].
///
/// The window scrolls only as far as it must from [previousStart], so the
/// selection walks to an edge before the list moves under it. It always takes
/// exactly `min(entryCount, slots)` rows (one when [slots] is below one), so
/// repaints keep the frame's height. Scrolled-away entries get a marker row
/// at that edge once there are at least three slots. Selecting
/// [firstSelectable] or [lastSelectable] scrolls all the way, so leading or
/// trailing separators are not left hidden behind a marker.
MenuWindow menuWindow({
  required int entryCount,
  required int slots,
  required int selected,
  required int previousStart,
  int firstSelectable = 0,
  int? lastSelectable,
}) {
  if (entryCount <= slots) {
    return MenuWindow.all(entryCount);
  }
  if (slots < 3) {
    final int size = slots < 1 ? 1 : slots;
    int start = previousStart.clamp(0, entryCount - size);
    if (selected < start) {
      start = selected;
    } else if (selected >= start + size) {
      start = selected - size + 1;
    }
    return MenuWindow(start: start, end: start + size);
  }
  final int bottomStart = entryCount - slots + 1;
  MenuWindow at(int start) {
    if (start <= 0) {
      return MenuWindow(start: 0, end: slots - 1, moreBelow: true);
    }
    if (start >= bottomStart) {
      return MenuWindow(start: bottomStart, end: entryCount, moreAbove: true);
    }
    return MenuWindow(
      start: start,
      end: start + slots - 2,
      moreAbove: true,
      moreBelow: true,
    );
  }

  if (selected <= firstSelectable && selected < slots - 1) {
    return at(0);
  }
  if (selected >= (lastSelectable ?? entryCount - 1) &&
      selected >= bottomStart) {
    return at(bottomStart);
  }
  final MenuWindow current = at(previousStart);
  if (selected < current.start) {
    return at(selected);
  }
  if (selected >= current.end) {
    // A middle window holds slots - 2 entries; end it on the selection.
    return at(selected - slots + 3);
  }
  return current;
}

/// Spend spare rows on selectable entries only. Never hide an option to
/// make room for padding, and leave some space for the preceding prompt.
int menuItemHeight(int entries, int selectable, int slots) {
  if (selectable == 0) return 1;
  return 1 + ((slots - entries - 2) ~/ selectable).clamp(0, 2);
}

/// Index of the entry drawn on screen row [row], or null when that row is not
/// an entry row: the frame's first row is its top border, the "more" markers
/// of [window] are not entries, and its last rows are the footer and the
/// bottom border.
///
/// [frameTop] is the screen row the top border occupies, as the last draw
/// measured it.
int? menuEntryAtRow({
  required int row,
  required int frameTop,
  required MenuWindow window,
  int itemHeight = 1,
  List<MenuEntry<Object?>>? entries,
}) {
  final int slot = row - frameTop - 1 - (window.moreAbove ? 1 : 0);
  if (slot < 0) return null;
  if (itemHeight > 1 && entries != null) {
    int bottom = 0;
    for (int i = window.start; i < window.end; i++) {
      bottom += entries[i].isSeparator ? 1 : itemHeight;
      if (slot < bottom) return i;
    }
    return null;
  }
  final int index = window.start + slot;
  if (index >= window.end) {
    return null;
  }
  return index;
}

/// The screen rows a frame of [frameHeight] rows drawn at [top] occupies, both
/// inclusive: the band that has to be erased to take the frame off the screen.
///
/// The cursor parks on [top] — the row the top border occupied — so whatever
/// the caller prints next lands in the menu's place.
({int top, int bottom}) menuClearBand({
  required int top,
  required int frameHeight,
}) => (top: top, bottom: top + frameHeight - 1);

/// The cursor moves that erase a frame of [frameHeight] rows when the terminal
/// does not report a cursor position, starting from where a draw parks the
/// cursor: column 1 of the frame's last row.
///
/// [up] reaches the frame's first row, [erase] rows are then erased downward
/// (each erase advances a row), and [back] returns to the first row.
({int up, int erase, int back}) menuClearMoves({required int frameHeight}) =>
    (up: frameHeight - 1, erase: frameHeight, back: frameHeight);

/// Columns a framed row spends on its borders and their padding: `│ ` and
/// ` │`.
const int _menuChromeWidth = 4;

/// Columns a border spends around its inlay: `┌─ `, a trailing space, and the
/// closing corner.
const int _menuInlayChromeWidth = 5;

/// Columns a rule spends around an inlaid heading: `── ` and the space before
/// the tail.
const int _menuRuleChromeWidth = 4;

/// Shortest tail an inlaid run keeps after it, so a title or heading never
/// runs into the corner it is inlaid before.
const int _menuInlayTailWidth = 2;

/// Shortest border that still has room for a readable inlaid run. Below this
/// the border is drawn solid instead.
const int _menuMinInlayWidth = 8;

/// Whether [theme] forbids escape bytes entirely (`NO_COLOR`, a dumb terminal,
/// captured output). Caller-supplied colors — an entry's [MenuEntry.labelColor]
/// or [MenuEntry.badgeColor], a pre-styled detail — are dropped there rather
/// than emitted unbalanced, so the frame is byte-for-byte plain text.
bool _isColorless(MonitorTheme theme) => theme.depth == ColorDepth.none;

/// Forces [text] to exactly [width] visible columns, clipping or padding as
/// needed, so every emitted row lines up under the borders.
String _menuForceWidth(String text, int width) {
  final int safe = width < 0 ? 0 : width;
  return Ansi.padVisible(Ansi.clipVisible(text, safe), safe);
}

/// A border row of [width] columns with [inlay] set into it after the corner:
/// `┌─ INLAY ────┐`. Falls back to a solid rule when the border is too narrow
/// to read an inlay in, and clips an inlay that would not fit.
String _menuBorder({
  required String left,
  required String right,
  required String inlay,
  required int width,
  required MonitorTheme theme,
}) {
  final MonitorGlyphs glyphs = theme.glyphs;
  if (theme.panel.isNotEmpty && width >= _menuMinInlayWidth) {
    final title = left == glyphs.frameTl;
    final label = Ansi.ellipsize(inlay, width - 4, glyphs.ellipsis);
    final rule = title
        ? theme.paint(
            glyphs.frameH * (width - 4 - Ansi.visibleLength(label)),
            theme.divider,
          )
        : '';
    return theme.surface(
      _menuForceWidth('  $label  $rule', width),
      theme.canvas,
    );
  }
  final String tone = theme.frame;
  if (width < _menuMinInlayWidth || Ansi.visibleLength(inlay) == 0) {
    final String solid = '$left${glyphs.frameH * (width - 2)}$right';
    return _menuForceWidth(theme.paint(solid, tone), width);
  }
  final String clipped = Ansi.clipVisible(
    inlay,
    width - _menuInlayChromeWidth - _menuInlayTailWidth,
  );
  final int fill = width - _menuInlayChromeWidth - Ansi.visibleLength(clipped);
  final StringBuffer buffer = StringBuffer()
    ..write(theme.paint('$left${glyphs.frameH} ', tone))
    ..write(clipped)
    ..write(
      theme.paint(' ${glyphs.frameH * (fill < 0 ? 0 : fill)}$right', tone),
    );
  return _menuForceWidth(buffer.toString(), width);
}

/// Wraps [content] in the frame's vertical rules, padded to [width] columns.
///
/// A selected row is painted as a bar spanning everything between the rules:
/// the background is re-asserted after every reset the content carries, or the
/// bar would break up wherever a badge or detail ends its own styling.
String _menuFramedRow(
  String content, {
  required bool isSelected,
  required int width,
  required MonitorTheme theme,
}) {
  final int inner = width - _menuChromeWidth < 0 ? 0 : width - _menuChromeWidth;
  final String body = Ansi.padVisible(Ansi.clipVisible(content, inner), inner);
  if (theme.panel.isNotEmpty) {
    return theme.surface(
      _menuForceWidth('  $body  ', width),
      isSelected ? theme.selectionBar : theme.panel,
    );
  }
  final String rule = theme.paint(theme.glyphs.frameV, theme.frame);
  final String bar = isSelected ? theme.selectionBar : '';
  if (bar.isEmpty) {
    return _menuForceWidth('$rule $body $rule', width);
  }
  final String painted = body.replaceAll(Ansi.reset, '${Ansi.reset}$bar');
  return _menuForceWidth('$rule$bar $painted ${Ansi.reset}$rule', width);
}

/// A separator drawn as a rule across the frame's [inner] columns, with
/// [heading] — already uppercased, so it is sized as it is drawn — inlaid:
/// `── SECTION ──────`.
String _menuSeparatorRow(
  String heading, {
  required int inner,
  required MonitorTheme theme,
}) {
  final String dash = theme.glyphs.frameH;
  if (heading.isEmpty || inner < _menuMinInlayWidth) {
    return theme.paint(dash * inner, theme.frame);
  }
  final String text = Ansi.clipVisible(
    heading,
    inner - _menuRuleChromeWidth - _menuInlayTailWidth,
  );
  final int fill = inner - _menuRuleChromeWidth - Ansi.visibleLength(text);
  return theme.paint('$dash$dash ', theme.divider) +
      theme.paint(text, '${theme.bold}${theme.accent}') +
      theme.paint(' ${dash * (fill < 0 ? 0 : fill)}', theme.divider);
}

/// An inlaid run styled for [theme]: the tone where the theme has color, and
/// stripped of any escapes the caller brought where it has none — the same
/// rule the frame's rows follow.
String _menuInlay(String text, String tone, MonitorTheme theme) =>
    _isColorless(theme) ? Ansi.strip(text) : theme.paint(text, tone);

/// Styles a caller-provided run — a menu footer or an entry detail — that may
/// already carry its own escapes: pre-styled text is passed through, plain text
/// gets the faint tone, and a colorless theme gets neither.
String _menuCallerText(String text, MonitorTheme theme) {
  if (_isColorless(theme)) {
    return Ansi.strip(text);
  }
  return text.contains('\x1B') ? text : theme.paint(text, theme.muted);
}

/// The line a finished prompt leaves in its place: `✓ Prompt · value`.
///
/// Shared by every prompt that answers in a line — the menu, line input,
/// secrets, confirmations — so they all report the same shape. [valueTone]
/// overrides the tone of [value] (a declined confirmation is faint, not ok).
/// A colorless theme emits the same text with no escape bytes at all, and an
/// ascii theme swaps the check for `*` rather than emitting a rune the
/// terminal cannot draw.
String renderPromptResult({
  required String prompt,
  required String value,
  required MonitorTheme theme,
  String? valueTone,
}) =>
    '${theme.paint(theme.glyphs.check, theme.ok)} '
    '${theme.paint(prompt, '${theme.bold}${theme.text}')} '
    '${theme.paint('·', theme.faint)} '
    '${theme.paint(value, valueTone ?? theme.ok)}';

/// The terminal rows of one menu frame, in draw order: the top border with
/// [title] inlaid, [itemHeight] rows per option in [window] and
/// its "more" markers, the footer row when [footer] is set, and the bottom
/// border with [hint] inlaid. Separators always occupy one row.
///
/// The box is sized for every entry, not only the visible ones, so it keeps
/// its width while the window scrolls.
///
/// The box is sized to its widest content and never wider than one column
/// short of [columns]. A row that reaches the last column soft-wraps into a
/// second terminal line, which makes the frame taller than the repaint
/// arithmetic expects and leaves stale copies of its top rows behind on every
/// refresh.
List<String> renderMenuRows<T>(
  List<MenuEntry<T>> entries, {
  required int selected,
  required String title,
  required String hint,
  required String? footer,
  required int columns,
  required MonitorTheme theme,
  MenuWindow? window,
  int itemHeight = 1,
  List<String>? modalNotes,
  int padding = 0,
}) {
  final MenuWindow shown = window ?? MenuWindow.all(entries.length);
  final int maxWidth = columns > 1 ? columns - 1 : 1;
  int labelWidth = 0;
  int badgeWidth = 0;
  for (final MenuEntry<T> entry in entries) {
    if (entry.selectable) {
      final int label = Ansi.visibleLength(entry.label);
      if (label > labelWidth) labelWidth = label;
    }
    final String? badge = entry.badge;
    if (badge != null) {
      final int columns = Ansi.visibleLength(badge);
      if (columns > badgeWidth) badgeWidth = columns;
    }
  }
  final bool hasShortcuts = entries.any(
    (MenuEntry<T> e) => e.selectable && e.shortcut != null,
  );

  // Entry content is width-independent, so it is built first and its widest
  // row sizes the box. Separators are rules across the frame, so they can only
  // be drawn once that width is known.
  final List<String?> contents = <String?>[
    for (int i = 0; i < entries.length; i++)
      entries[i].isSeparator
          ? null
          : _renderEntryContent<T>(
              entries[i],
              isSelected: i == selected,
              labelWidth: labelWidth,
              badgeWidth: badgeWidth,
              hasShortcuts: hasShortcuts,
              theme: theme,
            ),
  ];
  final String styledFooter = footer == null
      ? ''
      : _menuCallerText(footer, theme);
  // Headings and the title are drawn uppercased, so they are measured that way
  // too: uppercasing can change a string's length.
  final List<String> headings = <String>[
    for (final MenuEntry<T> entry in entries)
      entry.isSeparator ? entry.label.toUpperCase() : '',
  ];
  final String upperTitle = title.toUpperCase();
  int hidden(int from, int to) {
    int count = 0;
    for (int i = from; i < to; i++) {
      if (entries[i].selectable) count++;
    }
    return count;
  }

  final String? above = shown.moreAbove
      ? _menuMoreRow(theme.glyphs.moreAbove, hidden(0, shown.start), theme)
      : null;
  final String? below = shown.moreBelow
      ? _menuMoreRow(
          theme.glyphs.moreBelow,
          hidden(shown.end, entries.length),
          theme,
        )
      : null;

  int contentWidth = 0;
  void demand(int width) {
    if (width > contentWidth) {
      contentWidth = width;
    }
  }

  /// Width the frame needs for a run inlaid in a border rather than in a row:
  /// the border's own chrome and tail, less the side padding a row spends.
  int inlayDemand(String text) =>
      Ansi.visibleLength(text) +
      _menuInlayChromeWidth +
      _menuInlayTailWidth -
      _menuChromeWidth;

  for (int i = 0; i < entries.length; i++) {
    final String? content = contents[i];
    if (content != null) {
      demand(Ansi.visibleLength(content));
    } else if (headings[i].isNotEmpty) {
      demand(
        Ansi.visibleLength(headings[i]) +
            _menuRuleChromeWidth +
            _menuInlayTailWidth,
      );
    }
  }
  if (footer != null) {
    demand(Ansi.visibleLength(styledFooter));
  }
  if (above != null) demand(Ansi.visibleLength(above));
  if (below != null) demand(Ansi.visibleLength(below));
  demand(inlayDemand(upperTitle));
  demand(inlayDemand(hint));
  if (modalNotes != null) {
    demand(46);
    for (final note in modalNotes) {
      demand(Ansi.visibleLength(note));
    }
  } else if (theme.panel.isNotEmpty) {
    demand(68);
  }

  final int desired = contentWidth + _menuChromeWidth;
  final int width = desired > maxWidth ? maxWidth : desired;
  final int inner = width - _menuChromeWidth < 0 ? 0 : width - _menuChromeWidth;

  if (modalNotes != null) {
    String row(String text, [bool selected = false]) => theme.surface(
      _menuForceWidth(text, inner),
      selected ? theme.selectionBar : theme.panel,
    );
    return renderPanel(
      title: upperTitle,
      width: width,
      theme: theme,
      emphasis: PanelEmphasis.active,
      content: [
        for (final note in modalNotes) row(theme.paint(note, theme.text)),
        if (padding > 0) row(''),
        if (above != null) row(above),
        for (int i = shown.start; i < shown.end; i++)
          if (entries[i].isSeparator)
            row(_menuSeparatorRow(headings[i], inner: inner, theme: theme))
          else
            for (int line = 0; line < itemHeight; line++)
              row(
                line == (itemHeight - 1) ~/ 2 ? contents[i]! : '',
                i == selected,
              ),
        if (below != null) row(below),
        if (footer != null) row(styledFooter),
        if (padding > 0) row(''),
        row(theme.paint(hint, theme.muted)),
      ],
    );
  }
  return <String>[
    _menuBorder(
      left: theme.glyphs.frameTl,
      right: theme.glyphs.frameTr,
      inlay: _menuInlay(upperTitle, '${theme.bold}${theme.textStrong}', theme),
      width: width,
      theme: theme,
    ),
    if (above != null)
      _menuFramedRow(above, isSelected: false, width: width, theme: theme),
    for (int i = shown.start; i < shown.end; i++)
      for (
        int line = 0;
        line < (entries[i].isSeparator ? 1 : itemHeight);
        line++
      )
        _menuFramedRow(
          entries[i].isSeparator
              ? _menuSeparatorRow(headings[i], inner: inner, theme: theme)
              : line == (itemHeight - 1) ~/ 2
              ? contents[i]!
              : '',
          isSelected: contents[i] != null && i == selected,
          width: width,
          theme: theme,
        ),
    if (below != null)
      _menuFramedRow(below, isSelected: false, width: width, theme: theme),
    if (footer != null)
      _menuFramedRow(
        styledFooter,
        isSelected: false,
        width: width,
        theme: theme,
      ),
    _menuBorder(
      left: theme.glyphs.frameBl,
      right: theme.glyphs.frameBr,
      inlay: _menuInlay(hint, theme.muted, theme),
      width: width,
      theme: theme,
    ),
  ];
}

/// A faint marker row for entries scrolled out of view: `↓ 12 more`.
String _menuMoreRow(String glyph, int count, MonitorTheme theme) {
  final String text = count > 0 ? '$glyph $count more' : glyph;
  return _isColorless(theme) ? text : theme.paint(text, theme.faint);
}

/// One entry's content, without the frame around it: marker, hotkey chip,
/// label, badge, and detail columns.
String _renderEntryContent<T>(
  MenuEntry<T> entry, {
  required bool isSelected,
  required int labelWidth,
  required int badgeWidth,
  required bool hasShortcuts,
  required MonitorTheme theme,
}) {
  final bool colorless = _isColorless(theme);
  final String marker = isSelected
      ? theme.paint(theme.glyphs.selector, '${theme.bold}${theme.accent}')
      : ' ';
  // Shortcut keys render as small [k] button chips, lit on the selected row;
  // menus without any shortcuts drop the column entirely.
  final String key = !hasShortcuts
      ? ''
      : entry.shortcut == null
      ? '    '
      : ' ${theme.paint('[', theme.faint)}'
            '${theme.paint(entry.shortcut!, isSelected ? theme.accent : theme.faint)}'
            '${theme.paint(']', theme.faint)}';
  final String? labelColor = colorless ? null : entry.labelColor;
  final String padded = Ansi.padVisible(entry.label, labelWidth);
  final String label = isSelected
      ? theme.paint(padded, '${theme.bold}${labelColor ?? theme.textStrong}')
      : labelColor == null
      ? theme.paint(padded, theme.text)
      : theme.paint(padded, labelColor);
  final StringBuffer line = StringBuffer('$marker$key  $label');
  if (entry.badge != null) {
    final String badge = Ansi.padVisible(entry.badge!, badgeWidth);
    line.write('  ');
    line.write(
      colorless ? badge : theme.paint(badge, entry.badgeColor ?? theme.faint),
    );
  } else if (badgeWidth > 0) {
    line.write('  ${' ' * badgeWidth}');
  }
  if (entry.detail != null && entry.detail!.isNotEmpty) {
    line.write('  ${_menuCallerText(entry.detail!, theme)}');
  }
  return line.toString();
}
