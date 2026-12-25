part of 'menu.dart';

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

  /// Frame rows the window takes at one row an entry.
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

/// The parts of a menu that answer to the pointer.
enum MenuPart { entry, tab, filter, chip }

/// One of them: [index] counts the menu's entries, tabs or chips.
typedef MenuTarget = ({MenuPart part, int index});

/// A drawn menu: its card and what each part of it does.
class MenuFrame {
  const MenuFrame({
    required this.rows,
    required this.areas,
    required this.window,
  });

  final List<String> rows;
  final List<PromptArea<MenuTarget>> areas;

  /// The run of [MenuList.listed] on screen.
  final MenuWindow window;
}

/// Columns a card row spends on its borders and their padding.
const int _cardChrome = 4;

/// Columns the bottom border spends around its chips, and the top border
/// around its title.
const int _borderChrome = 6;

/// Narrowest a menu gets when the terminal has the room.
const int _menuMinInner = 46;

/// Whether [theme] forbids escape bytes entirely (`NO_COLOR`, a dumb terminal,
/// captured output). Caller-supplied colors — an entry's [MenuEntry.labelColor]
/// or [MenuEntry.badgeColor], a pre-styled detail — are dropped there rather
/// than emitted unbalanced, so the frame is byte-for-byte plain text.
bool _isColorless(MonitorTheme theme) => theme.depth == ColorDepth.none;

/// Forces [text] to exactly [width] visible columns, so a background reaches
/// both edges.
String _fit(String text, int width, MonitorTheme theme) =>
    Ansi.padVisible(Ansi.ellipsize(text, width, theme.glyphs.ellipsis), width);

/// Styles a caller-provided run — a menu footer or an entry detail — that may
/// already carry its own escapes: pre-styled text is passed through, plain text
/// gets the muted tone, and a colorless theme gets neither.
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

/// Draws [list] as a card of at most [columns] by [lines]: the [notes] that
/// led to it, its tabs, the filter field, the entries, the [footer] and the
/// chips in the bottom border.
///
/// The card is sized for every entry of every tab, so it keeps its size while
/// the menu scrolls, changes tabs or is filtered. A menu taller than [lines]
/// shows a window around the selection, scrolled from [windowStart], with
/// "more" markers at the cut edges. [padded] adds blank rows where the card
/// has the room.
MenuFrame renderMenu<T>(
  MenuList<T> list, {
  required String title,
  required List<PromptKey> chips,
  required int columns,
  required int lines,
  required MonitorTheme theme,
  String? badge,
  String? footer,
  List<String> notes = const <String>[],
  bool padded = false,
  int? windowStart,
  MenuTarget? hovered,
  MenuTarget? pressed,
}) {
  final List<List<int>> pages = list.pages;
  final int tallest = pages.fold(
    0,
    (int most, List<int> page) => math.max(most, page.length),
  );
  final int fixed = 2 + notes.length + (footer == null ? 0 : 1);
  // The tabs and the filter take a row each, with a rule or a gap under it
  // that a short terminal gives up.
  final int bars = (list.tabs.isEmpty ? 0 : 1) + (list.canFilter ? 1 : 0);
  final bool airy = lines - fixed - 2 * bars >= math.min(tallest, 6);
  final int head = fixed + (airy ? 2 * bars : bars);
  int gaps = padded
      ? 2 + (notes.isEmpty ? 0 : 1) + (footer == null ? 0 : 1)
      : 0;
  if (lines - head - gaps < tallest) gaps = 0;
  final int slots = math.max(1, lines - head - gaps);

  int selectableIn(List<int> page) =>
      page.where((int index) => list.entries[index].selectable).length;
  final int spacious = pages
      .map(
        (List<int> page) =>
            menuItemHeight(page.length, selectableIn(page), slots),
      )
      .reduce(math.min);
  int rowsOf(List<int> page, int height) =>
      page.length + (height - 1) * selectableIn(page);
  final int body = math.min(
    slots,
    pages.map((List<int> page) => rowsOf(page, spacious)).reduce(math.max),
  );
  // Matches come from every tab, so they can outgrow the tallest one.
  final int itemHeight = rowsOf(list.listed, spacious) <= body ? spacious : 1;

  final int at = list.selected == null
      ? 0
      : math.max(0, list.listed.indexOf(list.selected!));
  final MenuWindow window = itemHeight > 1
      ? MenuWindow.all(list.listed.length)
      : menuWindow(
          entryCount: list.listed.length,
          slots: body,
          selected: at,
          previousStart: windowStart ?? at - math.max(0, body - 3) ~/ 2,
          firstSelectable: list.choices.isEmpty
              ? 0
              : list.listed.indexOf(list.choices.first),
          lastSelectable: list.choices.isEmpty
              ? null
              : list.listed.indexOf(list.choices.last),
        );

  final Map<int, String> labels = _entryRows(list, theme);
  final List<ButtonSpec> buttons = promptChips(chips);
  final List<TabSpec> tabs = <TabSpec>[
    for (final (int index, String heading) in list.tabs.indexed)
      TabSpec(id: '$index', label: heading),
  ];
  final String styledFooter = footer == null
      ? ''
      : _menuCallerText(footer, theme);
  final int inner = math.max(
    1,
    math.min(
      columns - _cardChrome,
      <int>[
        _menuMinInner,
        Ansi.visibleLength(title) +
            (badge == null ? 0 : Ansi.visibleLength(badge) + 2) +
            _borderChrome -
            _cardChrome,
        buttons.fold(
              -1,
              (int sum, ButtonSpec chip) => sum + 1 + chipWidth(chip, theme),
            ) +
            _borderChrome -
            _cardChrome,
        tabs.fold(
          -1,
          (int sum, TabSpec tab) => sum + 3 + Ansi.visibleLength(tab.label),
        ),
        Ansi.visibleLength(styledFooter),
        ...notes.map(Ansi.visibleLength),
        ...labels.values.map(Ansi.visibleLength),
      ].reduce(math.max),
    ),
  );
  final int width = inner + _cardChrome;

  final List<String> content = <String>[];
  final List<PromptArea<MenuTarget>> areas = <PromptArea<MenuTarget>>[];
  void row(String text, {String background = '', MenuTarget? target}) {
    if (target != null) {
      areas.add((
        target: target,
        row: content.length + 1,
        start: 1,
        end: width - 1,
      ));
    }
    content.add(theme.surface(_fit(text, inner, theme), background));
  }

  void gap(bool wanted) {
    if (wanted) row('');
  }

  bool lit(MenuTarget target) => target == hovered || target == pressed;
  String? hotIndex(MenuPart part, MenuTarget? target) =>
      target?.part == part ? '${target!.index}' : null;

  gap(gaps > 0);
  for (final String note in notes) {
    row(theme.paint(note, theme.text));
  }
  gap(gaps > 0 && notes.isNotEmpty);
  if (tabs.isNotEmpty) {
    final TabBarRender bar = renderTabBar(
      tabs: tabs,
      activeId: list.query.isEmpty ? '${list.tab}' : '',
      hotId: hotIndex(MenuPart.tab, hovered),
      width: inner,
      theme: theme,
      tall: true,
    );
    for (int line = 0; line < (airy ? 2 : 1); line++) {
      for (final ButtonSpan span in bar.spans) {
        areas.add((
          target: (part: MenuPart.tab, index: int.parse(span.id)),
          row: content.length + 1,
          start: span.colStart + 2,
          end: span.colEnd + 2,
        ));
      }
      row(
        line == 0
            ? bar.rows[1]
            : bar.rows[2] +
                  theme.paint(
                    theme.glyphs.frameH * (inner - bar.width),
                    theme.divider,
                  ),
      );
    }
  }
  if (list.canFilter) {
    const MenuTarget target = (part: MenuPart.filter, index: 0);
    row(
      _filterRow(list, inner, theme),
      background: lit(target) ? theme.selectionBar : theme.alternateRow,
      target: target,
    );
    gap(airy);
  }
  final int firstRow = content.length;
  int hidden(Iterable<int> cut) =>
      cut.where((int index) => list.entries[index].selectable).length;
  if (window.moreAbove) {
    row(
      _menuMoreRow(
        theme.glyphs.moreAbove,
        hidden(list.listed.take(window.start)),
        theme,
      ),
    );
  }
  for (final int index in list.listed.sublist(window.start, window.end)) {
    final MenuEntry<T> entry = list.entries[index];
    if (entry.isSeparator) {
      row(_headingRow(menuHeading(entry.label), inner, theme));
      continue;
    }
    for (int line = 0; line < itemHeight; line++) {
      row(
        line == (itemHeight - 1) ~/ 2 ? labels[index]! : '',
        background: index == list.selected ? theme.selectionBar : '',
        target: (part: MenuPart.entry, index: index),
      );
    }
  }
  if (list.listed.isEmpty) row(theme.paint(' No matches', theme.muted));
  if (window.moreBelow) {
    row(
      _menuMoreRow(
        theme.glyphs.moreBelow,
        hidden(list.listed.skip(window.end)),
        theme,
      ),
    );
  }
  while (content.length < firstRow + body) {
    row('');
  }
  gap(gaps > 0 && footer != null);
  if (footer != null) row(styledFooter);
  gap(gaps > 0);

  final CardRender card = renderCard(
    title: title,
    badge: badge,
    styledBadge: badge,
    content: content,
    buttons: buttons,
    width: width,
    theme: theme,
    primaryId: '0',
    hoveredId: hotIndex(MenuPart.chip, hovered),
    pressedId: hotIndex(MenuPart.chip, pressed),
  );
  for (final ButtonSpan span in card.spans) {
    areas.add((
      target: (part: MenuPart.chip, index: int.parse(span.id)),
      row: card.rows.length - 1,
      start: span.colStart,
      end: span.colEnd,
    ));
  }
  return MenuFrame(rows: card.rows, areas: areas, window: window);
}

/// A section heading over the entries it introduces, or a plain rule.
String _headingRow(String heading, int inner, MonitorTheme theme) {
  final String text = heading.isEmpty
      ? ''
      : '${Ansi.clipVisible(heading, inner - 1)} ';
  return theme.paint(text, theme.muted) +
      theme.paint(
        theme.glyphs.frameH * math.max(0, inner - Ansi.visibleLength(text)),
        theme.divider,
      );
}

/// The filter field: what was typed and how many entries are left, or the key
/// that opens it.
String _filterRow(MenuList<Object?> list, int inner, MonitorTheme theme) {
  final String key = theme.paint(' / ', '${theme.bold}${theme.accent}');
  if (!list.filtering) return key + theme.paint('Filter', theme.muted);
  final String count = '${list.choices.length} ';
  final int room = math.max(1, inner - 5 - count.length);
  final ({String text, int back}) view = promptFieldView(
    list.queryCharacters,
    cursor: list.queryCharacters.length,
    width: room,
  );
  final String typed =
      theme.paint(view.text, theme.textStrong) +
      (_isColorless(theme) ? '_' : theme.paint(' ', Ansi.inverse));
  return key +
      Ansi.padVisible(typed, room + 2) +
      theme.paint(count, theme.muted);
}

/// A faint marker row for entries scrolled out of view: `↓ 12 more`.
String _menuMoreRow(String glyph, int count, MonitorTheme theme) =>
    theme.paint(count > 0 ? '$glyph $count more' : glyph, theme.faint);

/// Every entry's row, by its index: marker, key, checkbox, label, badge and
/// detail in shared columns.
Map<int, String> _entryRows(MenuList<Object?> list, MonitorTheme theme) {
  final List<MenuEntry<Object?>> entries = <MenuEntry<Object?>>[
    for (final MenuEntry<Object?> entry in list.entries)
      if (entry.selectable) entry,
  ];
  final int labelWidth = entries.fold(
    0,
    (int most, MenuEntry<Object?> entry) =>
        math.max(most, Ansi.visibleLength(entry.label)),
  );
  final int badgeWidth = entries.fold(
    0,
    (int most, MenuEntry<Object?> entry) =>
        math.max(most, Ansi.visibleLength(entry.badge ?? '')),
  );
  final bool keys = entries.any(
    (MenuEntry<Object?> entry) => entry.shortcut != null,
  );
  return <int, String>{
    for (final (int index, MenuEntry<Object?> entry) in list.entries.indexed)
      if (entry.selectable)
        index: _entryRow(
          entry,
          isSelected: index == list.selected,
          labelWidth: labelWidth,
          badgeWidth: badgeWidth,
          keys: keys,
          theme: theme,
        ),
  };
}

String _entryRow(
  MenuEntry<Object?> entry, {
  required bool isSelected,
  required int labelWidth,
  required int badgeWidth,
  required bool keys,
  required MonitorTheme theme,
}) {
  final bool colorless = _isColorless(theme);
  final String accent = '${theme.bold}${theme.accent}';
  final StringBuffer line = StringBuffer(
    isSelected ? theme.paint(theme.glyphs.selector, accent) : ' ',
  );
  final String? shortcut = entry.shortcut;
  if (keys) {
    final bool filled = theme.alternateRow.isNotEmpty;
    line.write(
      shortcut == null
          ? '    '
          : theme.paint(filled ? '  $shortcut ' : ' [$shortcut]', theme.accent),
    );
  }
  line.write('  ');
  final bool? checked = entry.checked;
  if (checked != null) {
    line.write(
      checked ? theme.paint('[x] ', accent) : theme.paint('[ ] ', theme.muted),
    );
  }
  final String detail = entry.detail ?? '';
  final String badge = entry.badge ?? '';
  // Only a column with another one after it is padded, so a clipped row never
  // ends in an ellipsis over blanks.
  String column(String text, int width, bool last) {
    final String plain = colorless ? Ansi.strip(text) : text;
    return last ? plain : Ansi.padVisible(plain, width);
  }

  final String label = column(
    entry.label,
    labelWidth,
    badge.isEmpty && detail.isEmpty,
  );
  final String? labelColor = colorless ? null : entry.labelColor;
  line.write(
    isSelected
        ? theme.paint(label, '${theme.bold}${labelColor ?? theme.textStrong}')
        : theme.paint(label, labelColor ?? theme.text),
  );
  if (badgeWidth > 0 && (badge.isNotEmpty || detail.isNotEmpty)) {
    final String text = column(badge, badgeWidth, detail.isEmpty);
    line.write(
      '  ${colorless ? text : theme.paint(text, entry.badgeColor ?? theme.muted)}',
    );
  }
  if (detail.isNotEmpty) line.write('  ${_menuCallerText(detail, theme)}');
  return line.toString();
}
