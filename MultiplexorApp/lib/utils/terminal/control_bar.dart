/// The controls a page keeps in one place under its content: solid tiles
/// whose color says what they do.
///
/// Everything in this library is pure: no clock reads, no IO, no mutation.
library;

import 'dart:math' as math;

import 'ansi.dart';
import 'button.dart';
import 'theme.dart';

typedef Control = (ControlTone tone, ButtonSpec button);

/// A longer label than this sets no width for the tiles beside it.
const int _evenLabel = 12;

const int _labelGap = 3;

/// Places [left] and [right] at the two ends of a bar [width] columns wide
/// with [label] after [left]. [tall] gives the tiles an edge above and below.
/// Every row carries the same spans.
List<ButtonRowRender> layoutControls({
  required List<Control> left,
  required List<Control> right,
  required int width,
  required MonitorTheme theme,
  required bool tall,
  String label = '',
  String? hoveredId,
  String? pressedId,
}) {
  final List<Control> shown = <Control>[...left];
  int aside = label.isEmpty ? 0 : Ansi.visibleLength(label) + 2 * _labelGap;
  _Fit fit = _Fit.roomy;
  while (_bar(<Control>[...shown, ...right], fit, theme) + aside > width) {
    if (fit == _Fit.tight && aside > 0) {
      aside = 0;
    } else if (fit != _Fit.values.last) {
      fit = _Fit.values[fit.index + 1];
    } else if (shown.isNotEmpty) {
      shown.removeLast();
    } else {
      break;
    }
  }
  final List<Control> all = <Control>[...shown, ...right];
  final int even = _evenWidth(all, fit, theme);
  final List<StringBuffer> rows = <StringBuffer>[
    for (int i = 0; i < (tall ? 3 : 1); i++) StringBuffer(),
  ];
  final List<ButtonSpan> spans = <ButtonSpan>[];
  int x = 0;
  void space(int to) {
    for (final StringBuffer row in rows) {
      row.write(' ' * (to - x));
    }
    x = to;
  }

  void place(List<Control> controls) {
    for (final (int index, Control control) in controls.indexed) {
      if (index > 0) space(x + 1);
      final (ControlTone tone, ButtonSpec button) = control;
      final int size =
          math.max(_natural(button, fit, theme), even) + 2 * fit.pad;
      final List<String> tile = _tile(
        button,
        tone,
        fit,
        size,
        theme,
        tall: tall,
        state: buttonStateFor(button, hoveredId, pressedId),
      );
      for (final (int row, String cells) in tile.indexed) {
        rows[row].write(cells);
      }
      if (button.enabled) {
        spans.add(ButtonSpan(id: button.id, colStart: x, colEnd: x + size));
      }
      x += size;
    }
  }

  place(shown);
  if (aside > 0) {
    final int size = Ansi.visibleLength(label);
    space(x + _labelGap);
    for (final (int row, StringBuffer buffer) in rows.indexed) {
      buffer.write(
        row == rows.length ~/ 2
            ? theme.paint(label, '${theme.bold}${theme.accent}')
            : ' ' * size,
      );
    }
    x += size;
  }
  if (right.isNotEmpty) {
    space(math.max(x, width - _bar(right, fit, theme, even: even)));
    place(right);
  }
  return <ButtonRowRender>[
    for (final StringBuffer row in rows)
      ButtonRowRender(row: row.toString(), spans: spans),
  ];
}

/// How much a bar gives up to fit, from nothing to its keys and counts.
enum _Fit {
  roomy(pad: 3),
  close(pad: 2),
  tight(pad: 1),
  keyless(pad: 1, keys: false),
  bare(pad: 1, keys: false, counts: false);

  const _Fit({required this.pad, this.keys = true, this.counts = true});

  final int pad;
  final bool keys;
  final bool counts;
}

String _text(ButtonSpec button, _Fit fit, MonitorTheme theme) {
  final String label = fit.counts
      ? button.label
      : button.label.replaceFirst(RegExp(r' \d+$'), '');
  return button.menu ? '$label ${theme.glyphs.dropdown}' : label;
}

int _natural(ButtonSpec button, _Fit fit, MonitorTheme theme) =>
    Ansi.visibleLength(_text(button, fit, theme)) +
    (fit.keys && button.shortcut != null
        ? Ansi.visibleLength(button.shortcut!) + 2
        : 0);

int _evenWidth(List<Control> controls, _Fit fit, MonitorTheme theme) =>
    fit.pad == 1
    ? 0
    : controls
          .map((Control control) => _natural(control.$2, fit, theme))
          .where((int size) => size <= _evenLabel)
          .fold(0, math.max);

int _bar(List<Control> controls, _Fit fit, MonitorTheme theme, {int? even}) {
  final int least = even ?? _evenWidth(controls, fit, theme);
  int size = -1;
  for (final (ControlTone _, ButtonSpec button) in controls) {
    size +=
        1 + math.max<int>(_natural(button, fit, theme), least) + 2 * fit.pad;
  }
  return size;
}

List<String> _tile(
  ButtonSpec button,
  ControlTone tone,
  _Fit fit,
  int size,
  MonitorTheme theme, {
  required bool tall,
  required ButtonState state,
}) {
  final String key = fit.keys && button.shortcut != null
      ? '${button.shortcut}  '
      : '';
  final String text = _text(button, fit, theme);
  final int slack = size - Ansi.visibleLength(key) - Ansi.visibleLength(text);
  final String lead = ' ' * (slack ~/ 2);
  final String tail = ' ' * (slack - slack ~/ 2);
  final bool off = state == ButtonState.disabled;
  final ControlFill fill = theme.controlFill(
    tone,
    off: off,
    hot: state == ButtonState.hover,
    pressed: state == ButtonState.pressed,
  );
  if (fill.background.isEmpty) {
    final String plain = '[${lead.substring(1)}$key$text${tail.substring(1)}]';
    final String row = theme.paint(
      plain,
      off
          ? theme.faint
          : state == ButtonState.normal
          ? theme.textStrong
          : '${theme.bold}${theme.accent}',
    );
    return tall ? <String>[' ' * size, row, ' ' * size] : <String>[row];
  }
  final String middle = theme.surface(
    lead +
        theme.paint(key, '${theme.bold}${fill.key}') +
        theme.paint(text, off ? fill.label : '${theme.bold}${fill.label}') +
        tail,
    fill.background,
  );
  if (!tall) return <String>[middle];
  if (theme.glyphs.isAscii) {
    final String edge = theme.surface(' ' * size, fill.background);
    return <String>[edge, middle, edge];
  }
  return <String>[
    theme.paint('▄' * size, fill.edge),
    middle,
    theme.paint('▀' * size, fill.edge),
  ];
}
