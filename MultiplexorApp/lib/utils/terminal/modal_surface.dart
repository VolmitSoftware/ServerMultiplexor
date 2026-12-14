import 'ansi.dart';
import 'theme.dart';

/// Keep the original workspace visible on each side of a centered card.
/// Strip styling before cropping so half of a wide character or a trailing
/// background color can never bleed into the next region.
List<String> modalSurface({
  required List<String> base,
  required List<String> card,
  required int columns,
  required int lines,
  required MonitorTheme theme,
}) {
  final width = card.isEmpty
      ? 0
      : Ansi.visibleLength(card.first).clamp(0, columns);
  final left = (columns - width) ~/ 2;
  final top = ((lines - card.length) ~/ 2).clamp(0, lines);
  final dim = switch (theme.depth) {
    ColorDepth.truecolor => Ansi.fgRgb(63, 78, 90),
    ColorDepth.ansi256 => Ansi.fg256(239),
    _ => theme.dim,
  };
  String dark(String text) =>
      theme.surface(theme.paint(text, dim), theme.canvas);
  String fit(String text, int size) =>
      Ansi.padVisible(Ansi.clipVisible(text, size), size);
  return List.generate(lines, (y) {
    final row = fit(y < base.length ? Ansi.strip(base[y]) : '', columns);
    final i = y - top;
    if (i < -1 || i > card.length) return dark(row);
    final start = left > 0 ? left - 1 : left;
    final end = left + width < columns ? left + width + 1 : columns;
    final middle = i < 0 || i >= card.length
        ? dark(' ' * (end - start))
        : dark(' ' * (left - start)) +
              theme.surface(fit(card[i], width), theme.panel) +
              dark(' ' * (end - left - width));
    return dark(Ansi.clipVisible(row, start)) +
        middle +
        dark(Ansi.skipPlainColumns(row, end));
  });
}
