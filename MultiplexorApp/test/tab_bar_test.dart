import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/button.dart';
import 'package:multiplexor/utils/terminal/tab_bar.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

const List<TabSpec> _tabs = <TabSpec>[
  TabSpec(id: 'local', label: 'Local', key: '1', badge: '10/19'),
  TabSpec(id: 'remote', label: 'Remote', key: '2'),
  TabSpec(id: 'projects', label: 'Projects', key: '3', badge: '2 building'),
];

MonitorTheme _color() => MonitorTheme.detect(
  env: <String, String>{'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

void main() {
  test('brackets mark the active tab where there is no colour', () {
    final TabBarRender bar = renderTabBar(
      tabs: _tabs,
      activeId: 'remote',
      width: 80,
      theme: MonitorTheme.plain(),
    );
    expect(
      bar.rows.single,
      ' 1 Local 10/19  [2 Remote]  3 Projects 2 building ',
    );
  });

  test('every tab has a click target over its own label', () {
    final TabBarRender bar = renderTabBar(
      tabs: _tabs,
      activeId: 'local',
      width: 80,
      theme: _color(),
    );
    final String row = Ansi.strip(bar.rows.single);
    expect(bar.spans.map((ButtonSpan span) => span.id), <String>[
      'local',
      'remote',
      'projects',
    ]);
    for (final ButtonSpan span in bar.spans) {
      final String label = _tabs
          .firstWhere((TabSpec tab) => tab.id == span.id)
          .label;
      expect(row.substring(span.colStart, span.colEnd), contains(label));
    }
  });

  test('the active tab is a filled block and a hovered one lights up', () {
    final MonitorTheme theme = _color();
    final TabBarRender bar = renderTabBar(
      tabs: _tabs,
      activeId: 'local',
      hotId: 'remote',
      width: 80,
      theme: theme,
    );
    final List<String> cells = bar.rows.single.split('Remote');
    expect(cells.first, contains(theme.selectionBar));
    expect(cells.first, contains(theme.alternateRow));
    expect(cells.last, isNot(contains(theme.selectionBar)));
  });

  test('a tall bar underlines the active tab and rules off the rest', () {
    final MonitorTheme theme = _color();
    final TabBarRender bar = renderTabBar(
      tabs: _tabs,
      activeId: 'remote',
      width: 80,
      theme: theme,
      tall: true,
    );
    expect(bar.rows, hasLength(3));
    final ButtonSpan active = bar.spans[1];
    final String rule = bar.rows[2];
    final int start = Ansi.visibleLength(rule.split(theme.accent).first);
    expect(start, active.colStart);
    for (final String row in bar.rows) {
      expect(Ansi.visibleLength(row), bar.width);
    }
  });

  test('badges go first, then keys, then the tabs furthest away', () {
    String at(int width, String active) => Ansi.strip(
      renderTabBar(
        tabs: _tabs,
        activeId: active,
        width: width,
        theme: MonitorTheme.plain(),
      ).rows.single,
    );
    expect(at(40, 'local'), '[1 Local]  2 Remote   3 Projects ');
    expect(at(29, 'local'), '[Local]  Remote   Projects ');
    expect(at(19, 'projects'), ' Remote  [Projects]');
    expect(at(5, 'projects').length, lessThanOrEqualTo(5));
  });

  test('a focused bar fills its active tab with the primary colour', () {
    final MonitorTheme theme = _color();
    String at({required bool focused}) => renderTabBar(
      tabs: _tabs,
      activeId: 'local',
      width: 80,
      theme: theme,
      focused: focused,
    ).rows.single;
    expect(at(focused: true), contains(theme.primaryButton));
    expect(at(focused: false), isNot(contains(theme.primaryButton)));
    expect(Ansi.strip(at(focused: true)), Ansi.strip(at(focused: false)));
  });

  test('a badge can carry a warning tone', () {
    final MonitorTheme theme = _color();
    final TabBarRender bar = renderTabBar(
      tabs: <TabSpec>[
        TabSpec(id: 'a', label: 'A', badge: '3 issues', tone: theme.warn),
      ],
      activeId: 'a',
      width: 40,
      theme: theme,
    );
    expect(bar.rows.single, contains('${theme.warn} 3 issues'));
  });

  test('stepping wraps in both directions', () {
    expect(stepTab(_tabs, 'local', 1), 'remote');
    expect(stepTab(_tabs, 'projects', 1), 'local');
    expect(stepTab(_tabs, 'local', -1), 'projects');
  });
}
