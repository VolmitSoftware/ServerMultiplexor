import 'package:multiplexor/utils/prompt/menu.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:test/test.dart';

/// Build & tuning in short: three sections, shortcuts in the first two.
List<MenuEntry<String>> tuning() => <MenuEntry<String>>[
  const MenuEntry<String>.separator('build'),
  const MenuEntry<String>('Build server jar', value: 'jar', shortcut: 'b'),
  const MenuEntry<String>('Show build cache', value: 'cache'),
  const MenuEntry<String>.separator('plugins'),
  const MenuEntry<String>('Content', value: 'content', shortcut: 'c'),
  const MenuEntry<String>.separator('jvm'),
  const MenuEntry<String>('Heap size', value: 'heap', detail: '6G'),
  const MenuEntry<String>('Flag profile', value: 'flags'),
  const MenuEntry<String>('Console wrap', value: 'wrap'),
];

List<MenuEntry<int>> numbered(int count) => <MenuEntry<int>>[
  for (int i = 0; i < count; i++) MenuEntry<int>('Entry $i', value: i),
];

void type(MenuList<Object?> list, String text) {
  for (final String char in text.split('')) {
    list.edit(TermEvent(TermEventKind.char, char: char));
  }
}

List<String> labels(MenuList<Object?> list) => <String>[
  for (final int index in list.listed) list.entries[index].label,
];

String? selected(MenuList<Object?> list) =>
    list.selected == null ? null : list.entries[list.selected!].label;

void main() {
  group('headings', () {
    test('are shown in sentence case with JVM kept right', () {
      expect(menuHeading('installed'), 'Installed');
      expect(menuHeading('Remote branches'), 'Remote branches');
      expect(menuHeading('jvm'), 'JVM');
      expect(menuHeading('jvm flags'), 'JVM flags');
      expect(menuHeading(''), '');
    });
  });

  group('tabs', () {
    test('list one titled section at a time', () {
      final MenuList<String> list = MenuList<String>(tuning());
      expect(list.tabs, <String>['Build', 'Plugins', 'JVM']);
      expect(labels(list), <String>['Build server jar', 'Show build cache']);
      list.stepTab(1);
      expect(labels(list), <String>['Content']);
      list.stepTab(-2);
      expect(list.tab, 2);
      expect(selected(list), 'Heap size');
    });

    test('open on the section that holds the initial entry', () {
      final MenuList<String> list = MenuList<String>(tuning(), initialIndex: 7);
      expect(list.tab, 2);
      expect(selected(list), 'Flag profile');
    });

    test('come back to the entry they were left on', () {
      final MenuList<String> list = MenuList<String>(tuning())..move(1);
      list
        ..stepTab(1)
        ..stepTab(-1);
      expect(selected(list), 'Show build cache');
    });

    test('keep entries of no section in view', () {
      final MenuList<int> list = MenuList<int>(const <MenuEntry<int>>[
        MenuEntry<int>('Working tree'),
        MenuEntry<int>.separator('Worktrees'),
        MenuEntry<int>('lane'),
        MenuEntry<int>.separator('Branches'),
        MenuEntry<int>('main'),
        MenuEntry<int>.separator(),
        MenuEntry<int>('Refresh'),
      ]);
      expect(labels(list), <String>['Working tree', 'lane', '', 'Refresh']);
      expect(selected(list), 'Working tree');
      list.stepTab(1);
      expect(labels(list), <String>['Working tree', 'main', '', 'Refresh']);
      expect(selected(list), 'main');
    });

    test('a rule between two titled sections belongs to the first', () {
      final MenuList<int> list = MenuList<int>(const <MenuEntry<int>>[
        MenuEntry<int>.separator('one'),
        MenuEntry<int>('a'),
        MenuEntry<int>.separator(),
        MenuEntry<int>('b'),
        MenuEntry<int>.separator('two'),
        MenuEntry<int>('c'),
      ])..stepTab(1);
      expect(labels(list), <String>['c']);
    });

    test('are left out when only one section has a title', () {
      final MenuList<int> list = MenuList<int>(const <MenuEntry<int>>[
        MenuEntry<int>('Latest'),
        MenuEntry<int>.separator('installed'),
        MenuEntry<int>('26.3'),
      ]);
      expect(list.tabs, isEmpty);
      expect(list.listed, <int>[0, 1, 2]);
    });

    test('do not hide a shortcut', () {
      final MenuList<String> list = MenuList<String>(tuning(), initialIndex: 6);
      expect(list.shortcut('b'), 1);
      expect(list.shortcut('C'), 4);
      expect(list.shortcut('x'), isNull);
    });
  });

  group('moving', () {
    test('wraps over what is listed and skips rules', () {
      final MenuList<int> list = MenuList<int>(const <MenuEntry<int>>[
        MenuEntry<int>('a'),
        MenuEntry<int>.separator(),
        MenuEntry<int>('b'),
      ]);
      expect((list..move(1)).selected, 2);
      expect((list..move(1)).selected, 0);
      expect((list..move(-1)).selected, 2);
    });

    test('by pages stops at the ends', () {
      final MenuList<int> list = MenuList<int>(numbered(30));
      expect((list..page(8)).selected, 8);
      expect((list..page(-20)).selected, 0);
      expect((list..page(100)).selected, 29);
    });
  });

  group('filter', () {
    test('is offered above nine entries', () {
      expect(MenuList<int>(numbered(9)).canFilter, isFalse);
      expect(MenuList<int>(numbered(10)).canFilter, isTrue);
    });

    test('starts by typing only when no key has another use', () {
      expect(MenuList<int>(numbered(10)).typesToFilter, isTrue);
      expect(MenuList<int>(numbered(9)).typesToFilter, isFalse);
      expect(
        MenuList<int>(numbered(10), keysTaken: true).typesToFilter,
        isFalse,
      );
      expect(
        MenuList<int>(<MenuEntry<int>>[
          ...numbered(10),
          const MenuEntry<int>('Back', shortcut: 'q'),
        ]).typesToFilter,
        isFalse,
      );
    });

    test('matches every word in the label, badge or detail', () {
      final MenuList<int> list = MenuList<int>(const <MenuEntry<int>>[
        MenuEntry<int>('Paper lobby', detail: '26.3'),
        MenuEntry<int>('Paper hub', detail: '1.21.1'),
        MenuEntry<int>('Folia hub', badge: '\x1B[32mrunning\x1B[0m'),
      ])..openFilter();
      type(list, 'PAPER 26');
      expect(labels(list), <String>['Paper lobby']);
      list.closeFilter();
      list.openFilter();
      type(list, 'run');
      expect(labels(list), <String>['Folia hub']);
    });

    test('prefers an entry that starts with the query', () {
      final MenuList<int> list = MenuList<int>(const <MenuEntry<int>>[
        MenuEntry<int>('feature/main-menu'),
        MenuEntry<int>('main'),
      ])..openFilter();
      type(list, 'ma');
      expect(list.listed, <int>[0, 1]);
      expect(selected(list), 'main');
    });

    test('searches every tab and keeps the headings of the matches', () {
      final MenuList<String> list = MenuList<String>(tuning())..openFilter();
      type(list, 'co');
      expect(labels(list), <String>[
        'plugins',
        'Content',
        'jvm',
        'Console wrap',
      ]);
      expect(selected(list), 'Content');
      list.move(1);
      expect(list.closeFilter(), isTrue);
      expect(list.tab, 2);
      expect(selected(list), 'Console wrap');
      expect(list.closeFilter(), isFalse);
    });

    test('without a match selects nothing until it is edited', () {
      final MenuList<int> list = MenuList<int>(numbered(12))
        ..move(3)
        ..openFilter();
      type(list, 'zz');
      expect(list.listed, isEmpty);
      expect(list.selected, isNull);
      list
        ..move(1)
        ..page(5)
        ..first()
        ..last();
      expect(list.selected, isNull);
      list
        ..edit(const TermEvent(TermEventKind.backspace))
        ..edit(const TermEvent(TermEventKind.backspace));
      expect(list.query, isEmpty);
      expect(selected(list), 'Entry 3');
      type(list, 'zz');
      list.closeFilter();
      expect(selected(list), 'Entry 3');
    });

    test('closes with a Backspace in an empty field', () {
      final MenuList<int> list = MenuList<int>(numbered(12))..openFilter();
      list.edit(const TermEvent(TermEventKind.backspace));
      expect(list.filtering, isFalse);
    });

    test('ends when a tab is opened', () {
      final MenuList<String> list = MenuList<String>(tuning())..openFilter();
      type(list, 'heap');
      list.openTab(1);
      expect(list.filtering, isFalse);
      expect(labels(list), <String>['Content']);
    });

    test('survives entries that are replaced', () {
      final MenuList<int> list = MenuList<int>(numbered(12))..openFilter();
      type(list, '11');
      list.update(<MenuEntry<int>>[
        for (int i = 0; i < 12; i++)
          MenuEntry<int>('Entry $i', value: i, checked: i == 11),
      ]);
      expect(list.listed, <int>[11]);
      expect(list.selected, 11);
    });
  });
}
