/// The header every full-screen view shares: the brand, the tabs that move
/// between the views, and the controls of the one on screen.
library;

import '../utils/terminal/ansi.dart';
import '../utils/terminal/button.dart';
import '../utils/terminal/tab_bar.dart';
import '../utils/terminal/theme.dart';

enum AppTab {
  local('Local', '1'),
  remote('Remote', '2'),
  projects('Projects', '3');

  const AppTab(this.label, this.key);

  final String label;
  final String key;

  String get hitId => 'app:$name';

  AppTab step(int by) => values[(index + by) % values.length];

  static AppTab? forKey(String key) =>
      values.where((AppTab tab) => tab.key == key).firstOrNull;

  static AppTab? forHit(String id) =>
      values.where((AppTab tab) => tab.hitId == id).firstOrNull;
}

/// The rendered header. [spans] hold for every one of its [rows], [badged]
/// says whether the Projects badge found room.
class AppHeader {
  const AppHeader({
    required this.rows,
    required this.spans,
    required this.badged,
  });

  final List<String> rows;
  final List<ButtonSpan> spans;
  final bool badged;
}

typedef _Fit = ({
  String brand,
  bool summary,
  bool badge,
  bool tabKeys,
  bool controlKeys,
  int skip,
});

/// Lays the header out in [width] columns: one row, or three when [tall].
/// Short of room it gives up the [summary], the shortcuts of the [controls]
/// and then the controls from the front. The last [essential] ones also
/// outlive the badge. Without [tabs] the view's name stands in for them.
AppHeader renderAppHeader({
  required AppTab active,
  required int width,
  required bool tall,
  required MonitorTheme theme,
  required List<ButtonSpec> controls,
  String summary = '',
  String projectsBadge = '',
  String? projectsTone,
  String? primaryId,
  String? hoveredId,
  String? pressedId,
  int essential = 1,
  bool tabs = true,
}) {
  TabBarRender bar(_Fit fit) => renderTabBar(
    tabs: <TabSpec>[
      for (final AppTab tab in AppTab.values)
        TabSpec(
          id: tab.hitId,
          label: tab.label,
          key: fit.tabKeys ? tab.key : '',
          badge: fit.badge && tab == AppTab.projects ? projectsBadge : '',
          tone: projectsTone,
        ),
    ],
    activeId: active.hitId,
    width: width,
    theme: theme,
    hotId: hoveredId ?? pressedId,
    tall: tall,
  );
  int controlsWidth(_Fit fit) => controls
      .skip(fit.skip)
      .fold(
        0,
        (int sum, ButtonSpec button) =>
            sum + 1 + chipWidth(button, theme, showShortcut: fit.controlKeys),
      );
  int total(_Fit fit) =>
      (fit.brand.isEmpty ? 0 : fit.brand.length + 2) +
      (tabs ? bar(fit).width : active.label.length) +
      (fit.summary ? 3 + Ansi.visibleLength(summary) : 0) +
      controlsWidth(fit);

  // Set by the width alone, so the tabs stay put from one view to the next.
  final String brand = width >= 130
      ? 'MULTIPLEXOR'
      : width >= 68
      ? 'MUX'
      : '';
  final bool tabKeys = width >= 90;
  final int spare = (controls.length - essential).clamp(0, controls.length);
  _Fit fit({
    bool summary = false,
    bool badge = true,
    bool controlKeys = true,
    int skip = 0,
  }) => (
    brand: brand,
    summary: summary,
    badge: badge,
    tabKeys: tabKeys,
    controlKeys: controlKeys,
    skip: skip,
  );
  final List<_Fit> fits = <_Fit>[
    if (summary.isNotEmpty) fit(summary: true),
    for (int skip = 0; skip <= spare; skip++) ...<_Fit>[
      fit(skip: skip),
      fit(controlKeys: false, skip: skip),
    ],
    for (int skip = spare; skip <= controls.length; skip++)
      fit(badge: false, controlKeys: false, skip: skip),
  ];
  final _Fit shown = fits.firstWhere(
    (_Fit f) => total(f) <= width,
    orElse: () => fits.last,
  );

  final List<ButtonSpan> spans = <ButtonSpan>[];
  final StringBuffer top = StringBuffer();
  final StringBuffer row = StringBuffer();
  final StringBuffer rule = StringBuffer();
  int x = 0;
  void blank(int columns) {
    top.write(' ' * columns);
    rule.write(theme.paint(theme.glyphs.frameH * columns, theme.divider));
    x += columns;
  }

  if (shown.brand.isNotEmpty) {
    row.write(theme.paint(shown.brand, '${theme.bold}${theme.accent}'));
    row.write('  ');
    blank(shown.brand.length + 2);
  }
  if (tabs) {
    final TabBarRender rendered = bar(shown);
    spans.addAll(shiftSpans(rendered.spans, x));
    if (tall) {
      top.write(rendered.rows[0]);
      rule.write(rendered.rows[2]);
    }
    row.write(rendered.rows[tall ? 1 : 0]);
    x += rendered.width;
  } else {
    row.write(theme.paint(active.label, '${theme.bold}${theme.textStrong}'));
    blank(active.label.length);
  }
  if (shown.summary) {
    row.write('   ${theme.paint(summary, theme.muted)}');
    blank(3 + Ansi.visibleLength(summary));
  }
  final List<ButtonSpec> kept = controls.skip(shown.skip).toList();
  final int chips = controlsWidth(shown) - (kept.isEmpty ? 0 : 1);
  final int gap = width - x - chips;
  if (gap > 0) {
    row.write(' ' * gap);
    blank(gap);
  }
  if (kept.isNotEmpty) {
    final ButtonRowRender rendered = layoutChips(
      buttons: kept,
      width: chips,
      theme: theme,
      hoveredId: hoveredId,
      pressedId: pressedId,
      primaryId: primaryId,
      showShortcuts: shown.controlKeys,
    );
    spans.addAll(shiftSpans(rendered.spans, x));
    row.write(rendered.row);
    blank(chips);
  }
  String exact(StringBuffer text) =>
      Ansi.padVisible(Ansi.clipVisible(text.toString(), width), width);
  return AppHeader(
    rows: <String>[if (tall) exact(top), exact(row), if (tall) exact(rule)],
    badged: tabs && shown.badge && projectsBadge.isNotEmpty,
    spans: <ButtonSpan>[
      for (final ButtonSpan span in spans)
        if (span.colEnd <= width) span,
    ],
  );
}
