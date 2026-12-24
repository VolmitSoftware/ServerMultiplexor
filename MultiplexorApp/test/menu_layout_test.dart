import 'package:multiplexor/utils/prompt/prompt_pointer.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
// Re-exports the menu library and the Ansi helpers alongside the Ui facade.
import 'package:multiplexor/utils/user_prompt.dart';
import 'package:test/test.dart';

List<MenuEntry<String>> menuEntries() => <MenuEntry<String>>[
  const MenuEntry<String>.separator('servers'),
  const MenuEntry<String>(
    'leaf-26.2',
    value: 'leaf',
    badge: '◐ starting',
    badgeColor: Ansi.yellow,
    detail: ':25565  active',
  ),
  const MenuEntry<String>(
    'Create many',
    value: 'many',
    shortcut: 'm',
    detail: 'one server per type',
  ),
  const MenuEntry<String>(
    'Wipe everything',
    value: 'wipe',
    labelColor: Ansi.red,
    detail: 'every consumer',
  ),
];

/// [menuEntries] with a second titled section, so both become tabs.
List<MenuEntry<String>> tabbedEntries() => <MenuEntry<String>>[
  ...menuEntries(),
  const MenuEntry<String>.separator('jvm'),
  const MenuEntry<String>('Heap size', value: 'heap', detail: '6G'),
  const MenuEntry<String>('Flag profile', value: 'flags', detail: 'aikar'),
];

List<MenuEntry<int>> numbered(int count) => <MenuEntry<int>>[
  for (int i = 0; i < count; i++) MenuEntry<int>('Entry $i', value: i),
];

const List<PromptKey> chips = <PromptKey>[
  (key: 'Enter', label: 'Select', event: TermEvent(TermEventKind.enter)),
  (key: 'Esc', label: 'Back', event: TermEvent(TermEventKind.escape)),
];

/// What an interactive terminal resolves to: 256 colors, unicode glyphs.
MonitorTheme colorTheme() => MonitorTheme.detect(
  env: const <String, String>{'TERM': 'xterm-256color', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

/// 16 colors: no fills, and a selection bar in inverse video.
MonitorTheme basicTheme() => MonitorTheme.detect(
  env: const <String, String>{'TERM': 'xterm', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

MenuFrame render<T>(
  MenuList<T> list, {
  String title = 'Multiplexor',
  int columns = 100,
  int lines = 40,
  MonitorTheme? theme,
  String? footer,
  List<String> notes = const <String>[],
  bool padded = false,
  int? windowStart,
  MenuTarget? hovered,
}) => renderMenu<T>(
  list,
  title: title,
  chips: chips,
  columns: columns,
  lines: lines,
  theme: theme ?? MonitorTheme.plain(),
  footer: footer,
  notes: notes,
  padded: padded,
  windowStart: windowStart,
  hovered: hovered,
);

/// The content of card row [row], between the borders and their padding.
String inner(MenuFrame frame, int row) {
  final String plain = Ansi.strip(frame.rows[row]);
  return plain.substring(2, plain.length - 2).trimRight();
}

/// What a click on the first cell showing [text] would hit.
MenuTarget? under(MenuFrame frame, String text) {
  for (final (int row, String line) in frame.rows.indexed) {
    final String plain = Ansi.strip(line);
    final int offset = plain.indexOf(text);
    if (offset < 0) continue;
    final PromptPointer<MenuTarget> pointer = PromptPointer<MenuTarget>()
      ..areas = frame.areas;
    return pointer.at(
      TermEvent(
        TermEventKind.mouseDown,
        row: row + 1,
        col: Ansi.visibleLength(plain.substring(0, offset)) + 1,
      ),
    );
  }
  fail('"$text" is not on screen');
}

void main() {
  group('Ui.theme', () {
    tearDown(() => Ui.themeOverride = null);

    test('is detected once and reused', () {
      Ui.themeOverride = null;
      expect(identical(Ui.theme, Ui.theme), isTrue);
    });

    test('yields to an override and goes back to detection when cleared', () {
      final MonitorTheme detected = Ui.theme;
      Ui.themeOverride = MonitorTheme.plainAscii();
      expect(Ui.theme.glyphs.isAscii, isTrue);
      Ui.themeOverride = null;
      expect(identical(Ui.theme, detected), isTrue);
    });
  });

  group('menuWindow', () {
    test('shows every entry when they fit', () {
      final MenuWindow window = menuWindow(
        entryCount: 5,
        slots: 5,
        selected: 4,
        previousStart: 0,
      );
      expect(window.start, 0);
      expect(window.end, 5);
      expect(window.moreAbove, isFalse);
      expect(window.moreBelow, isFalse);
    });

    test('opens at the top with a "more below" row', () {
      final MenuWindow window = menuWindow(
        entryCount: 32,
        slots: 21,
        selected: 0,
        previousStart: 0,
      );
      expect(window.start, 0);
      expect(window.end, 20);
      expect(window.moreAbove, isFalse);
      expect(window.moreBelow, isTrue);
      expect(window.rows, 21);
    });

    test('scrolls one entry at a time to keep the selection last', () {
      final MenuWindow window = menuWindow(
        entryCount: 32,
        slots: 21,
        selected: 20,
        previousStart: 0,
      );
      expect(window.end, 21);
      expect(window.moreAbove, isTrue);
      expect(window.moreBelow, isTrue);
      expect(window.rows, 21);
    });

    test('keeps the window while the selection stays inside it', () {
      final MenuWindow window = menuWindow(
        entryCount: 32,
        slots: 21,
        selected: 10,
        previousStart: 5,
      );
      expect(window.start, 5);
    });

    test('ends at the last entry without a "more below" row', () {
      final MenuWindow window = menuWindow(
        entryCount: 32,
        slots: 21,
        selected: 31,
        previousStart: 0,
      );
      expect(window.start, 12);
      expect(window.end, 32);
      expect(window.moreAbove, isTrue);
      expect(window.moreBelow, isFalse);
    });

    test('snaps to the top for the first selectable entry', () {
      final MenuWindow window = menuWindow(
        entryCount: 32,
        slots: 10,
        selected: 1,
        previousStart: 8,
        firstSelectable: 1,
      );
      expect(window.start, 0);
      expect(window.moreAbove, isFalse);
    });

    test('drops the indicators when there is no room for them', () {
      final MenuWindow window = menuWindow(
        entryCount: 32,
        slots: 2,
        selected: 9,
        previousStart: 0,
      );
      expect(window.start, 8);
      expect(window.end, 10);
      expect(window.moreAbove, isFalse);
      expect(window.moreBelow, isFalse);
    });

    test('always fits the slots and shows the selection', () {
      for (int count = 1; count <= 12; count++) {
        for (int slots = 0; slots <= 14; slots++) {
          for (int selected = 0; selected < count; selected++) {
            for (int previous = -3; previous <= count + 3; previous++) {
              final MenuWindow window = menuWindow(
                entryCount: count,
                slots: slots,
                selected: selected,
                previousStart: previous,
              );
              final String at =
                  'count=$count slots=$slots selected=$selected '
                  'previous=$previous -> ${window.start}..${window.end}';
              expect(selected, greaterThanOrEqualTo(window.start), reason: at);
              expect(selected, lessThan(window.end), reason: at);
              final int expected = count <= slots
                  ? count
                  : (slots < 1 ? 1 : slots);
              expect(window.rows, expected, reason: at);
              expect(
                window.moreAbove,
                window.start > 0 && slots >= 3,
                reason: at,
              );
              expect(
                window.moreBelow,
                window.end < count && slots >= 3,
                reason: at,
              );
            }
          }
        }
      }
    });
  });

  group('renderPromptResult', () {
    test('reports the prompt and its answer', () {
      final String line = renderPromptResult(
        prompt: 'Server platform',
        value: 'Paper',
        theme: colorTheme(),
      );
      expect(Ansi.strip(line), '✓ Server platform · Paper');
    });

    test('marks the answer with the theme glyph, not a hardcoded check', () {
      final MonitorTheme ascii = MonitorTheme.plainAscii();
      final String line = renderPromptResult(
        prompt: 'Server platform',
        value: 'Paper',
        theme: ascii,
      );
      expect(line, '${ascii.glyphs.check} Server platform · Paper');
      expect(line.startsWith('*'), isTrue);
    });

    test('tones the value with the theme, or with an override', () {
      final MonitorTheme theme = colorTheme();
      expect(
        renderPromptResult(prompt: 'Wipe', value: 'yes', theme: theme),
        contains('${theme.ok}yes'),
      );
      expect(
        renderPromptResult(
          prompt: 'Wipe',
          value: 'no',
          theme: theme,
          valueTone: theme.faint,
        ),
        contains('${theme.faint}no'),
      );
    });

    test('emits no escape bytes with a colorless theme', () {
      final String line = renderPromptResult(
        prompt: 'Instance name',
        value: 'paper-26.2',
        theme: MonitorTheme.plain(),
      );
      expect(line, '✓ Instance name · paper-26.2');
      expect(line, isNot(contains('\x1B')));
    });

    test('stays escape-free with a toned value at depth none', () {
      final MonitorTheme theme = MonitorTheme.plain();
      final String line = renderPromptResult(
        prompt: 'Wipe every instance?',
        value: 'no',
        theme: theme,
        valueTone: theme.faint,
      );
      expect(line, '✓ Wipe every instance? · no');
      expect(line, isNot(contains('\x1B')));
    });
  });

  group('renderMenu', () {
    test('is one card with its chips in the bottom border', () {
      final MenuFrame frame = render(
        MenuList<String>(menuEntries(), initialIndex: 2),
        title: 'Pick one',
        columns: 60,
        lines: 9,
        footer: '3 in total',
      );
      expect(frame.rows, <String>[
        '┌─ Pick one ──────────────────────────────────────────────┐',
        '│ Servers ─────────────────────────────────────────────── │',
        '│        leaf-26.2        ◐ starting  :25565  active      │',
        '│ ▸ [m]  Create many                  one server per type │',
        '│        Wipe everything              every consumer      │',
        '│ 3 in total                                              │',
        '└─ [Enter Select] [Esc Back] ─────────────────────────────┘',
      ]);
    });

    test('draws with ascii glyphs when unicode is unavailable', () {
      final MenuFrame frame = render(
        MenuList<String>(const <MenuEntry<String>>[
          MenuEntry<String>('alpha', value: 'a'),
        ]),
        title: 'Pick one',
        lines: 5,
        theme: MonitorTheme.plainAscii(),
      );
      expect(frame.rows, <String>[
        '+- Pick one -------------------------------------+',
        '| >  alpha                                       |',
        '+- [Enter Select] [Esc Back] --------------------+',
      ]);
    });

    test('keeps its rows even and inside the terminal at every size', () {
      final List<MenuList<Object?>> menus = <MenuList<Object?>>[
        MenuList<String>(tabbedEntries()),
        MenuList<int>(numbered(40), initialIndex: 25),
        MenuList<int>(numbered(40))
          ..openFilter()
          ..edit(const TermEvent(TermEventKind.char, char: '3')),
        MenuList<String>(<MenuEntry<String>>[
          MenuEntry<String>('生存服务器' * 12, detail: 'détail 界'),
          const MenuEntry<String>('lobby', detail: 'short'),
        ]),
      ];
      final List<MonitorTheme> themes = <MonitorTheme>[
        colorTheme(),
        basicTheme(),
        MonitorTheme.plain(),
        MonitorTheme.plainAscii(),
      ];
      for (final (int, int) size in <(int, int)>[
        (26, 7),
        (59, 20),
        (79, 24),
        (139, 44),
      ]) {
        for (final MenuList<Object?> menu in menus) {
          for (final MonitorTheme theme in themes) {
            final MenuFrame frame = render(
              menu,
              columns: size.$1,
              lines: size.$2,
              theme: theme,
              footer: 'paper 4d · purpur 4d · folia 4d · spigot 28d',
              notes: const <String>['Review'],
              padded: true,
            );
            final String reason = '$size ${theme.depth.name}';
            expect(
              frame.rows.map(Ansi.visibleLength).toSet(),
              hasLength(1),
              reason: reason,
            );
            expect(
              Ansi.visibleLength(frame.rows.first),
              lessThanOrEqualTo(size.$1),
              reason: reason,
            );
            expect(
              frame.rows.length,
              lessThanOrEqualTo(size.$2),
              reason: reason,
            );
            if (theme.depth == ColorDepth.none) {
              expect(frame.rows.join(), isNot(contains('\x1B')));
            }
          }
        }
      }
    });

    test('shows a window of a long menu with counted markers', () {
      final MenuFrame frame = render(
        MenuList<int>(numbered(9), initialIndex: 4),
        lines: 7,
      );
      expect(
        <String>[for (int row = 1; row < 6; row++) inner(frame, row)],
        <String>[
          '↑ 3 more',
          '   Entry 3',
          '▸  Entry 4',
          '   Entry 5',
          '↓ 3 more',
        ],
      );
      expect(under(frame, '3 more'), isNull);
      expect(under(frame, 'Entry 5'), (part: MenuPart.entry, index: 5));
    });

    test('gives an entry the rows it has to spare, all clickable', () {
      final MenuFrame frame = render(
        MenuList<String>(menuEntries(), initialIndex: 2),
        lines: 40,
        theme: colorTheme(),
      );
      for (int row = 5; row < 8; row++) {
        expect(frame.rows[row], contains(colorTheme().selectionBar));
        expect(
          frame.areas
              .singleWhere(
                (PromptArea<MenuTarget> area) =>
                    area.row == row && area.target.part == MenuPart.entry,
              )
              .target
              .index,
          2,
        );
      }
      expect(under(frame, 'Servers'), isNull);
    });

    test('adds blank rows only when every entry still fits', () {
      List<String> rows(int lines) => render(
        MenuList<int>(numbered(5)),
        lines: lines,
        footer: '5 left',
        notes: const <String>['Review'],
        padded: true,
      ).rows;
      expect(rows(9), hasLength(9));
      expect(Ansi.strip(rows(9)[1]), contains('Review'));
      expect(rows(13), hasLength(13));
      expect(rows(13)[1].substring(1, 40).trim(), isEmpty);
    });

    test('paints the selected row as one bar', () {
      final MonitorTheme theme = colorTheme();
      final MenuFrame frame = render(
        MenuList<String>(menuEntries()),
        lines: 9,
        theme: theme,
      );
      // Re-asserted after every inner reset, or the bar would break up.
      expect(
        frame.rows[2],
        contains('${Ansi.reset}${theme.selectionBar}${theme.text}'),
      );
      expect(frame.rows[3], isNot(contains(theme.selectionBar)));
    });

    test('uses inverse video for the bar at 16 colors', () {
      final MenuFrame frame = render(
        MenuList<String>(menuEntries()),
        lines: 9,
        theme: basicTheme(),
      );
      expect(frame.rows[2], contains(Ansi.inverse));
      expect(frame.rows[3], isNot(contains(Ansi.inverse)));
    });

    test('aligns details past wide labels', () {
      final MenuFrame frame = render(
        MenuList<int>(const <MenuEntry<int>>[
          MenuEntry<int>('生存服务器', detail: 'detail'),
          MenuEntry<int>('lobby', detail: 'detail'),
        ]),
        lines: 6,
      );
      int column(int row) {
        final String text = inner(frame, row);
        return Ansi.visibleLength(text.substring(0, text.indexOf('detail')));
      }

      expect(column(1), column(2));
    });

    test('marks a checkbox apart from its label', () {
      final MenuFrame frame = render(
        MenuList<int>(const <MenuEntry<int>>[
          MenuEntry<int>('paper', checked: true),
          MenuEntry<int>('folia', checked: false),
        ]),
        lines: 6,
      );
      expect(inner(frame, 1), '▸  [x] paper');
      expect(inner(frame, 2), '   [ ] folia');
    });
  });

  group('renderMenu with tabs', () {
    test('shows the headings as tabs and only the active section', () {
      final MenuList<String> list = MenuList<String>(tabbedEntries());
      final MenuFrame frame = render(list, lines: 9);
      expect(inner(frame, 1), '[Servers]  JVM');
      expect(inner(frame, 2), matches(RegExp(r'^─+$')));
      expect(frame.rows.join(), isNot(contains('Heap size')));
      expect(under(frame, 'JVM'), (part: MenuPart.tab, index: 1));
    });

    test('keeps its size on every tab', () {
      final MenuList<String> list = MenuList<String>(tabbedEntries());
      final List<String> first = render(list).rows;
      final List<String> second = render(list..stepTab(1)).rows;
      expect(second, hasLength(first.length));
      expect(second.first, first.first);
      expect(second.join(), contains('Heap size'));
    });

    test('gives up the rule below them on a short terminal', () {
      final MenuFrame frame = render(
        MenuList<String>(tabbedEntries()),
        lines: 5,
      );
      expect(frame.rows, hasLength(5));
      expect(inner(frame, 1), '[Servers]  JVM');
      expect(inner(frame, 2), contains('leaf-26.2'));
    });
  });

  group('renderMenu with a filter', () {
    test('has a field that opens it', () {
      final MenuFrame frame = render(MenuList<int>(numbered(12)), lines: 16);
      expect(frame.rows, hasLength(16));
      expect(inner(frame, 14), '   Entry 11');
      expect(inner(frame, 1), ' / Filter');
      expect(under(frame, 'Filter'), (part: MenuPart.filter, index: 0));
    });

    test('shows the query and how many entries match', () {
      final MenuList<int> list = MenuList<int>(numbered(12))..openFilter();
      final int height = render(list, lines: 16).rows.length;
      list.edit(const TermEvent(TermEventKind.char, char: '1'));
      final MenuFrame frame = render(list, lines: 16);
      expect(inner(frame, 1), matches(RegExp(r'^ / 1_ +3$')));
      expect(inner(frame, 2), isEmpty);
      expect(inner(frame, 3), '▸  Entry 1');
      expect(inner(frame, 5), '   Entry 11');
      expect(frame.rows, hasLength(height));
    });

    test('says when nothing matches', () {
      final MenuList<int> list = MenuList<int>(numbered(12))
        ..openFilter()
        ..edit(const TermEvent(TermEventKind.char, char: 'z'));
      expect(inner(render(list), 3), ' No matches');
    });
  });
}
