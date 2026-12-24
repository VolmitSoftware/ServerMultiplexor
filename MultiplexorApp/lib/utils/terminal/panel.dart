import 'ansi.dart';
import 'button.dart';
import 'theme.dart';

/// Visual emphasis for a panel's border, mapped to a theme border tone.
enum PanelEmphasis { normal, active, danger }

/// Resolves the border tone for [emphasis] from [theme].
String _borderTone(MonitorTheme theme, PanelEmphasis emphasis) {
  switch (emphasis) {
    case PanelEmphasis.normal:
      return theme.frame;
    case PanelEmphasis.active:
      return theme.frameActive;
    case PanelEmphasis.danger:
      return theme.danger;
  }
}

/// Clips [text] to at most [width] visible columns (never negative).
String _clip(String text, int width) =>
    Ansi.clipVisible(text, width < 0 ? 0 : width);

/// Forces [text] to exactly [width] visible columns, clipping or padding as
/// needed. A defensive final step so every emitted row satisfies the width
/// invariant even at the narrow, arithmetically awkward widths.
String _forceWidth(String text, int width) {
  final int safe = width < 0 ? 0 : width;
  return Ansi.padVisible(Ansi.clipVisible(text, safe), safe);
}

/// Builds the top border: an inlaid title (and optional badge) between the
/// frame corners. Follows the layout:
/// - with badge:    `┌─ TITLE ` + `─`*fill + ` BADGE ─┐`
/// - without badge: `┌─ TITLE ` + `─`*fill + `┐`
///
/// [styledTitle], when given, is inlaid verbatim in place of the panel's
/// own styling of [title] — it is measured with [Ansi.visibleLength] and
/// clipped with [Ansi.clipVisible], so a caller-owned run (a gradient
/// wordmark, say) keeps its escapes without breaking the width invariant.
/// [styledBadge] does the same for the badge, which the panel otherwise
/// paints faint: it is what lets a caller show the badge as hovered.
///
/// If title and badge together overflow [width], the badge is dropped
/// first. If the title alone still overflows, it is clipped to fit
/// `width - 6`. Below width 8 there is no room for a readable inlaid title
/// at all, so a solid border is rendered instead.
String _buildTopBorder({
  required String title,
  required String? styledTitle,
  required String? badge,
  required String? styledBadge,
  required int width,
  required MonitorTheme theme,
  required String borderTone,
}) {
  final MonitorGlyphs glyphs = theme.glyphs;

  if (width < 8) {
    final String solid =
        '${glyphs.frameTl}${glyphs.frameH * (width - 2)}${glyphs.frameTr}';
    return _forceWidth(theme.paint(solid, borderTone), width);
  }

  final String titleTone = '${theme.bold}${theme.textStrong}';
  final String inlay = styledTitle ?? theme.paint(title, titleTone);

  if (badge != null) {
    final String badgeInlay = styledBadge ?? theme.paint(badge, theme.faint);
    final int fill =
        width - 8 - Ansi.visibleLength(inlay) - Ansi.visibleLength(badgeInlay);
    if (fill >= 0) {
      final StringBuffer buffer = StringBuffer()
        ..write(theme.paint('${glyphs.frameTl}${glyphs.frameH} ', borderTone))
        ..write(inlay)
        ..write(theme.paint(' ${glyphs.frameH * fill} ', borderTone))
        ..write(badgeInlay)
        ..write(theme.paint(' ${glyphs.frameH}${glyphs.frameTr}', borderTone));
      return _forceWidth(buffer.toString(), width);
    }
  }

  final String clippedTitle = _clip(inlay, width - 6);
  final int fill = width - 5 - Ansi.visibleLength(clippedTitle);
  final StringBuffer buffer = StringBuffer()
    ..write(theme.paint('${glyphs.frameTl}${glyphs.frameH} ', borderTone))
    ..write(clippedTitle)
    ..write(
      theme.paint(' ${glyphs.frameH * (fill < 0 ? 0 : fill)}', borderTone),
    )
    ..write(theme.paint(glyphs.frameTr, borderTone));
  return _forceWidth(buffer.toString(), width);
}

/// Renders a titled panel box: a top border with the title (and optional
/// badge) inlaid, [content] rows wrapped between vertical rules, and a
/// bottom border carrying [footer], painted faint, when one is given. Every row of the result is exactly [width] visible
/// columns; the result always has `content.length + 2` rows.
///
/// [title] is styled by the panel (bold + [MonitorTheme.textStrong]). Pass
/// [styledTitle] to inlay a caller-styled run instead — a gradient wordmark,
/// for example — in which case [title] is still required as the plain
/// fallback text and the styled run is measured and clipped by visible
/// width so the invariant holds.
///
/// At `width <= 2` there is no room for corners or an inlaid title at all,
/// so every row (including content rows) collapses to a solid run of the
/// horizontal frame glyph.
List<String> renderPanel({
  required String title,
  String? styledTitle,
  String? badge,
  String? styledBadge,
  String? footer,
  required List<String> content,
  required int width,
  required MonitorTheme theme,
  PanelEmphasis emphasis = PanelEmphasis.normal,
}) {
  final int safeWidth = width < 0 ? 0 : width;
  final String borderTone = _borderTone(theme, emphasis);
  final MonitorGlyphs glyphs = theme.glyphs;

  if (safeWidth <= 2) {
    final String row = _forceWidth(
      theme.paint(glyphs.frameH * safeWidth, borderTone),
      safeWidth,
    );
    return List<String>.generate(content.length + 2, (int _) => row);
  }

  final List<String> rows = <String>[
    _buildTopBorder(
      title: title,
      styledTitle: styledTitle,
      badge: badge,
      styledBadge: styledBadge,
      width: safeWidth,
      theme: theme,
      borderTone: borderTone,
    ),
  ];

  final int innerWidth = safeWidth - 4 < 0 ? 0 : safeWidth - 4;
  final String frameV = theme.paint(glyphs.frameV, borderTone);
  for (final String line in content) {
    final String padded = Ansi.padVisible(_clip(line, innerWidth), innerWidth);
    rows.add(_forceWidth('$frameV $padded $frameV', safeWidth));
  }

  rows.add(
    _buildBottomBorder(
      footer: footer,
      width: safeWidth,
      theme: theme,
      borderTone: borderTone,
    ),
  );

  return rows;
}

/// Builds the bottom border: `└─ FOOTER ───┘` with [footer] painted faint,
/// or a solid rule when there is no footer or below width 8. A footer that
/// overflows is clipped so the rule keeps a two-column tail.
String _buildBottomBorder({
  required String? footer,
  required int width,
  required MonitorTheme theme,
  required String borderTone,
}) {
  final MonitorGlyphs glyphs = theme.glyphs;
  if (footer == null || footer.isEmpty || width < 8) {
    final String solid =
        '${glyphs.frameBl}${glyphs.frameH * (width - 2)}${glyphs.frameBr}';
    return _forceWidth(theme.paint(solid, borderTone), width);
  }
  final String text = _clip(footer, width - 7);
  final int fill = width - 5 - Ansi.visibleLength(text);
  final StringBuffer buffer = StringBuffer()
    ..write(theme.paint('${glyphs.frameBl}${glyphs.frameH} ', borderTone))
    ..write(theme.paint(text, theme.faint))
    ..write(
      theme.paint(
        ' ${glyphs.frameH * (fill < 0 ? 0 : fill)}${glyphs.frameBr}',
        borderTone,
      ),
    );
  return _forceWidth(buffer.toString(), width);
}

/// A rendered card and where its buttons landed on its last row.
class CardRender {
  const CardRender({required this.rows, required this.spans});

  final List<String> rows;
  final List<ButtonSpan> spans;
}

/// [renderPanel] with [buttons] set into the bottom border as chips.
CardRender renderCard({
  required String title,
  required List<String> content,
  required List<ButtonSpec> buttons,
  required int width,
  required MonitorTheme theme,
  String? badge,
  String? styledBadge,
  String? primaryId,
  String? hoveredId,
  String? pressedId,
  PanelEmphasis emphasis = PanelEmphasis.active,
}) {
  final List<String> rows = renderPanel(
    title: title,
    badge: badge,
    styledBadge: styledBadge,
    content: content,
    width: width,
    theme: theme,
    emphasis: emphasis,
  );
  final ButtonRowRender chips = layoutChips(
    buttons: buttons,
    width: width - 6,
    theme: theme,
    hoveredId: hoveredId,
    pressedId: pressedId,
    primaryId: primaryId,
  );
  if (chips.row.isEmpty) {
    return CardRender(rows: rows, spans: const <ButtonSpan>[]);
  }
  final MonitorGlyphs glyphs = theme.glyphs;
  final String tone = _borderTone(theme, emphasis);
  final int fill = width - 5 - Ansi.visibleLength(chips.row);
  rows.last =
      theme.paint('${glyphs.frameBl}${glyphs.frameH} ', tone) +
      chips.row +
      theme.paint(' ${glyphs.frameH * fill}${glyphs.frameBr}', tone);
  return CardRender(rows: rows, spans: shiftSpans(chips.spans, 3));
}

/// Flat section with two-column gutters. Keeps the same row and column
/// offsets as a panel so pointer targets work in monochrome terminals too.
List<String> renderSection({
  required String title,
  required List<String> content,
  required int width,
  required MonitorTheme theme,
  String? badge,
  String? styledBadge,
  String? footer,
  PanelEmphasis emphasis = PanelEmphasis.normal,
  bool shaded = false,
}) {
  if (theme.panel.isEmpty || width < 8) {
    return renderPanel(
      title: title,
      content: content,
      width: width,
      theme: theme,
      badge: badge,
      styledBadge: styledBadge,
      footer: footer,
      emphasis: emphasis,
    );
  }
  final inner = width - 4;
  final background = shaded ? theme.listRow : theme.canvas;
  final tone = switch (emphasis) {
    PanelEmphasis.normal => theme.textStrong,
    PanelEmphasis.active => theme.accent,
    PanelEmphasis.danger => theme.danger,
  };
  final badgeText = styledBadge ?? theme.paint(badge ?? '', theme.muted);
  final right = Ansi.visibleLength(badgeText) + 4 <= inner ? badgeText : '';
  final available = inner - Ansi.visibleLength(right);
  final heading = theme.paint(
    Ansi.ellipsize(
      title,
      right.isEmpty ? available : available - 2,
      theme.glyphs.ellipsis,
    ),
    '${theme.bold}$tone',
  );
  String row(String text) =>
      theme.surface('  ${_forceWidth(text, inner)}  ', background);
  return [
    row('${_forceWidth(heading, available)}$right'),
    for (final line in content) row(line),
    row(
      footer == null
          ? theme.paint(theme.glyphs.frameH * inner, theme.divider)
          : theme.paint(footer, theme.muted),
    ),
  ];
}

/// Pads or clips every row of [block] to exactly [width] visible columns.
List<String> padBlock(List<String> block, int width) {
  final int safeWidth = width < 0 ? 0 : width;
  return block
      .map((String row) => Ansi.padVisible(_clip(row, safeWidth), safeWidth))
      .toList();
}

/// Joins [blocks] side by side, separated by [gap]. Each block is first
/// normalized to its own max visible row width, then all blocks are padded
/// to the tallest block's height with all-spaces rows appended at the
/// bottom, before rows are joined column-wise.
List<String> joinBlocks(List<List<String>> blocks, {String gap = ' '}) {
  if (blocks.isEmpty) {
    return <String>[];
  }

  final List<int> widths = blocks.map((List<String> block) {
    int maxWidth = 0;
    for (final String row in block) {
      final int visible = Ansi.visibleLength(row);
      if (visible > maxWidth) {
        maxWidth = visible;
      }
    }
    return maxWidth;
  }).toList();

  int tallest = 0;
  for (final List<String> block in blocks) {
    if (block.length > tallest) {
      tallest = block.length;
    }
  }

  final List<List<String>> normalized = <List<String>>[];
  for (int i = 0; i < blocks.length; i++) {
    final List<String> padded = padBlock(blocks[i], widths[i]);
    while (padded.length < tallest) {
      padded.add(' ' * widths[i]);
    }
    normalized.add(padded);
  }

  final List<String> result = <String>[];
  for (int row = 0; row < tallest; row++) {
    final StringBuffer buffer = StringBuffer();
    for (int b = 0; b < normalized.length; b++) {
      if (b > 0) {
        buffer.write(gap);
      }
      buffer.write(normalized[b][row]);
    }
    result.add(buffer.toString());
  }
  return result;
}
