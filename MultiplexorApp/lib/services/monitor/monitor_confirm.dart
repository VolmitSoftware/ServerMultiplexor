/// The card that names what an action is about to touch and waits for yes.
library;

import 'dart:math' as math;

import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/button.dart';
import '../../utils/terminal/modal_surface.dart';
import '../../utils/terminal/panel.dart';
import '../../utils/terminal/term_events.dart';
import '../../utils/terminal/theme.dart';
import 'monitor_hitbox.dart';

/// One line of the card: a server and its state, or why it is left out.
typedef ConfirmRow = ({String name, String detail, bool skipped});

final class MonitorConfirm {
  MonitorConfirm({
    required this.title,
    required this.rows,
    required this.action,
    required this.run,
  });

  final String title;
  final List<ConfirmRow> rows;

  /// The label of the button that goes ahead.
  final String action;
  final void Function() run;

  static const String yesHitId = 'confirm:yes';
  static const String noHitId = 'confirm:no';

  bool _yes = true;
  int _first = 0;
  int _shown = 1;
  String? _pressed;

  /// The button the pointer has lit.
  bool get pointed => _yes;

  /// True goes ahead, false leaves, null keeps asking.
  bool? handle(TermEvent event, List<MonitorHitbox> hitboxes) {
    switch (event.kind) {
      case TermEventKind.enter:
        return _yes;
      case TermEventKind.escape || TermEventKind.ctrlC:
        return false;
      case TermEventKind.char:
        switch (event.char.toLowerCase()) {
          case 'y':
            return true;
          case 'n' || 'q':
            return false;
        }
      case TermEventKind.arrowLeft:
        _yes = true;
      case TermEventKind.arrowRight:
        _yes = false;
      case TermEventKind.tab:
        _yes = !_yes;
      case TermEventKind.arrowUp || TermEventKind.wheelUp:
        _scroll(-1);
      case TermEventKind.arrowDown || TermEventKind.wheelDown:
        _scroll(1);
      case TermEventKind.pageUp:
        _scroll(-_shown);
      case TermEventKind.pageDown:
        _scroll(_shown);
      case TermEventKind.mouseMove:
        final String? id = _at(event, hitboxes);
        if (id != null) _yes = id == yesHitId;
      case TermEventKind.mouseDown when event.button == 0:
        _pressed = _at(event, hitboxes);
      case TermEventKind.mouseUp when event.button == 0:
        final String? pressed = _pressed;
        _pressed = null;
        if (pressed != null && pressed == _at(event, hitboxes)) {
          return pressed == yesHitId;
        }
      default:
        break;
    }
    return null;
  }

  static String? _at(TermEvent event, List<MonitorHitbox> hitboxes) =>
      hitTest(hitboxes, row: event.row - 1, col: event.col - 1);

  void _scroll(int rows) =>
      _first = (_first + rows).clamp(0, math.max(0, this.rows.length - _shown));

  MonitorFrame render(
    MonitorFrame base,
    int columns,
    int lines,
    MonitorTheme theme,
  ) {
    final int width = math.min(columns, 60);
    final int inner = math.max(1, width - 4);
    final bool tall = lines >= 14;
    final int buttonRows = tall ? 3 : 1;
    // Borders, a gap above the buttons, and the buttons.
    _shown = math.max(
      1,
      math.min(rows.length, math.min(14, lines - buttonRows - 5)),
    );
    _scroll(0);
    final List<String> content = <String>[
      for (final ConfirmRow row in rows.skip(_first).take(_shown))
        _row(row, inner, theme),
      '',
      ..._buttons(inner, tall, theme),
    ];
    final List<String> card = renderPanel(
      title: title,
      badge: rows.length > _shown
          ? '${_first + 1}–${_first + _shown} / ${rows.length}'
          : null,
      content: content,
      width: width,
      theme: theme,
      emphasis: PanelEmphasis.danger,
    );
    final int top = ((lines - card.length) ~/ 2).clamp(0, lines);
    final int left = (columns - width) ~/ 2;
    final int row = top + 1 + _shown + 1 + buttonRows ~/ 2;
    final int half = (inner - 2) ~/ 2;
    return MonitorFrame(
      rows: modalSurface(
        base: base.rows,
        card: card,
        columns: columns,
        lines: lines,
        theme: theme,
      ),
      hitboxes: <MonitorHitbox>[
        for (final (int index, String id) in <String>[
          yesHitId,
          noHitId,
        ].indexed)
          MonitorHitbox(
            id: id,
            row: row,
            height: buttonRows,
            colStart: left + 2 + index * (half + 2),
            colEnd: left + 2 + index * (half + 2) + half,
            kind: MonitorHitKind.button,
          ),
      ],
    );
  }

  static String _row(ConfirmRow row, int width, MonitorTheme theme) {
    final int detail = math.min(
      Ansi.visibleLength(row.detail),
      math.max(0, width - 12),
    );
    final int room = width - detail - 2;
    final String name = Ansi.padVisible(
      theme.paint(
        Ansi.ellipsize(row.name, room, theme.glyphs.ellipsis),
        row.skipped ? theme.muted : theme.textStrong,
      ),
      room,
    );
    return '$name  ${theme.paint(Ansi.clipVisible(row.detail, detail), theme.muted)}';
  }

  List<String> _buttons(int width, bool tall, MonitorTheme theme) {
    final int half = (width - 2) ~/ 2;
    final List<String> yes = renderChoiceButton(
      key: 'y',
      label: action,
      width: half,
      theme: theme,
      marked: _yes,
      danger: true,
    );
    final List<String> no = renderChoiceButton(
      key: 'n',
      label: 'Cancel',
      width: half,
      theme: theme,
      marked: !_yes,
    );
    return <String>[
      for (final (int index, String left) in yes.indexed)
        if (tall || index == 1) '$left  ${no[index]}',
    ];
  }
}
