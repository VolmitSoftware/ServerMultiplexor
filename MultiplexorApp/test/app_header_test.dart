import 'package:multiplexor/services/app_header.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/button.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

const List<ButtonSpec> _controls = <ButtonSpec>[
  ButtonSpec(id: 'versions', label: 'Versions', shortcut: 'V'),
  ButtonSpec(id: 'view', label: 'View', menu: true),
  ButtonSpec(id: 'new', label: 'New server', shortcut: 'n'),
];

AppHeader _header(
  int width, {
  AppTab active = AppTab.local,
  bool tall = false,
  bool tabs = true,
  int essential = 1,
  MonitorTheme? theme,
}) => renderAppHeader(
  active: active,
  width: width,
  tall: tall,
  theme: theme ?? MonitorTheme.plain(),
  summary: '10/19 up',
  projectsBadge: '!3',
  controls: _controls,
  primaryId: 'new',
  essential: essential,
  tabs: tabs,
);

void main() {
  test('tabs sit left of the summary, controls end at the right edge', () {
    final String row = _header(134).rows.single;
    expect(
      row,
      startsWith(
        'MULTIPLEXOR  [1 Local]  2 Remote   3 Projects !3    10/19 up',
      ),
    );
    expect(row, endsWith('[V Versions] [View ▾] [n New server]'));
  });

  test('every row is exactly as wide as asked, at any width', () {
    for (final bool tall in <bool>[false, true]) {
      for (int width = 1; width < 140; width++) {
        final AppHeader header = _header(width, tall: tall);
        expect(header.rows, hasLength(tall ? 3 : 1));
        for (final String row in header.rows) {
          expect(Ansi.visibleLength(row), width, reason: '$width');
        }
        for (final ButtonSpan span in header.spans) {
          expect(span.colEnd, lessThanOrEqualTo(width));
        }
      }
    }
  });

  test('the tabs and the last control outlive everything else', () {
    final List<String> ids = <String>[
      for (final ButtonSpan span in _header(44).spans) span.id,
    ];
    expect(ids, <String>['app:local', 'app:remote', 'app:projects', 'new']);
  });

  test('essential controls outlive the badge', () {
    AppHeader at(int width) => _header(width, essential: 2);
    List<String> ids(int width) => <String>[
      for (final ButtonSpan span in at(width).spans)
        if (!span.id.startsWith('app:')) span.id,
    ];
    expect(ids(54), <String>['view', 'new']);
    expect(at(54).badged, isTrue);
    expect(ids(50), <String>['view', 'new']);
    expect(at(50).badged, isFalse);
    expect(ids(42), <String>['new']);
  });

  test('the tabs start in one place whatever controls a view has', () {
    for (int width = 48; width < 160; width++) {
      final Set<int> starts = <int>{
        for (final List<ButtonSpec> controls in <List<ButtonSpec>>[
          _controls,
          _controls.sublist(1),
          const <ButtonSpec>[],
        ])
          renderAppHeader(
            active: AppTab.local,
            width: width,
            tall: false,
            theme: MonitorTheme.plain(),
            controls: controls,
          ).spans[2].colStart,
      };
      expect(starts, hasLength(1), reason: '$width');
    }
  });

  test('targets cover the text they name', () {
    for (final int width in <int>[50, 76, 100, 134]) {
      final AppHeader header = _header(width);
      final String row = header.rows.single;
      for (final ButtonSpan span in header.spans) {
        final String text = row.substring(span.colStart, span.colEnd);
        final String label = switch (span.id) {
          'app:local' => 'Local',
          'app:remote' => 'Remote',
          'app:projects' => 'Projects',
          'versions' => 'Versions',
          'view' => 'View',
          _ => 'New server',
        };
        expect(text, contains(label), reason: '$width');
      }
    }
  });

  test('a tall header joins the active tab to its rule', () {
    final MonitorTheme theme = MonitorTheme.detect(
      env: <String, String>{'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
      isTty: true,
    );
    final AppHeader header = _header(
      120,
      tall: true,
      active: AppTab.projects,
      theme: theme,
    );
    final ButtonSpan tab = header.spans.firstWhere(
      (ButtonSpan span) => span.id == AppTab.projects.hitId,
    );
    expect(
      Ansi.visibleLength(header.rows[2].split(theme.accent).first),
      tab.colStart,
    );
  });

  test('on its own a view shows its name instead of tabs', () {
    final AppHeader header = _header(100, tabs: false, active: AppTab.projects);
    expect(header.rows.single, startsWith('MUX  Projects   10/19 up'));
    expect(
      header.spans.where((ButtonSpan span) => span.id.startsWith('app:')),
      isEmpty,
    );
  });

  test('keys, targets and stepping name the tabs', () {
    expect(AppTab.forKey('2'), AppTab.remote);
    expect(AppTab.forKey('x'), isNull);
    expect(AppTab.forHit(AppTab.projects.hitId), AppTab.projects);
    expect(AppTab.projects.step(1), AppTab.local);
    expect(AppTab.local.step(-1), AppTab.projects);
  });
}
