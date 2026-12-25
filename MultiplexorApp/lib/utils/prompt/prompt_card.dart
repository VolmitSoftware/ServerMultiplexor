import 'dart:math' as math;

import '../terminal/ansi.dart';
import '../terminal/button.dart';
import '../terminal/panel.dart';
import '../terminal/term_events.dart';
import '../terminal/term_io.dart';
import '../terminal/theme.dart';
import 'line_editor.dart';
import 'line_input.dart';
import 'menu.dart';
import 'prompt_layer.dart';
import 'prompt_pointer.dart';

const PromptKey _back = (
  key: 'Esc',
  label: 'Back',
  event: TermEvent(TermEventKind.escape),
);

/// A prompt other than a menu, in a dialog over the dashboard. Its chips
/// follow the pointer and send their key when clicked.
class _PromptCard {
  _PromptCard(this.dialog, this.chips);

  final PromptDialog dialog;
  final List<PromptKey> chips;
  final PromptPointer<TermEvent> pointer = PromptPointer<TermEvent>();
  final TermIo _io = TermIo.instance;

  int columns = 0;
  int lines = 0;

  int get width => PromptDialog.cardWidth(columns);

  /// Columns inside the card's borders and their padding.
  int get inner => math.max(1, width - 4);

  bool get _resized =>
      _io.terminalColumns != columns || _io.terminalLines != lines;

  /// Runs [body] with [draw] keeping the card on screen, and takes the card
  /// down however it ends.
  T run<T>(void Function() draw, T Function() body) {
    _io.setRawMode(true);
    _io.drainInput();
    _io.hideCursor();
    _io.enableMouse(hover: true);
    try {
      measure();
      draw();
      return body();
    } finally {
      dialog.close();
      _io.disableMouse();
      _io.showCursor();
      _io.setRawMode(false);
    }
  }

  void measure() {
    columns = _io.terminalColumns;
    lines = _io.terminalLines;
  }

  /// Draws [content] and the chips. [areas] are clickable parts of [content],
  /// by the event a click on them sends.
  void show({
    required String title,
    required List<String> content,
    List<PromptArea<TermEvent>> areas = const <PromptArea<TermEvent>>[],
    PanelEmphasis emphasis = PanelEmphasis.active,
    int? cursorRow,
    int? cursorColumn,
  }) {
    String? chip(TermEvent? event) {
      final int index = chips.indexWhere((PromptKey key) => key.event == event);
      return index < 0 ? null : '$index';
    }

    final CardRender card = renderCard(
      title: title,
      badge: PromptLayer.place,
      styledBadge: PromptLayer.placeBadge(MonitorTheme.cached),
      content: content,
      buttons: promptChips(chips),
      width: width,
      theme: MonitorTheme.cached,
      emphasis: emphasis,
      primaryId: chip(const TermEvent(TermEventKind.enter)),
      hoveredId: chip(pointer.hovered),
      pressedId: chip(pointer.pressed),
    );
    dialog.draw(card.rows, cursorRow: cursorRow, cursorColumn: cursorColumn);
    pointer
      ..top = dialog.top
      ..left = dialog.left
      ..areas = <PromptArea<TermEvent>>[
        if (!dialog.needsResize) ...<PromptArea<TermEvent>>[
          ...areas,
          for (final ButtonSpan span in card.spans)
            (
              target: chips[int.parse(span.id)].event,
              row: card.rows.length - 1,
              start: span.colStart,
              end: span.colEnd,
            ),
        ],
      ];
  }

  /// The next key, typed or clicked. Pointer moves and resizes only redraw.
  TermEvent read(void Function() draw) {
    while (true) {
      final TermEvent? event = _io.readEventTimeout(
        const Duration(milliseconds: 200),
      );
      if (_resized) {
        measure();
        pointer.hovered = pointer.pressed = null;
        draw();
      }
      if (event == null) continue;
      if (dialog.needsResize &&
          event.kind != TermEventKind.escape &&
          event.kind != TermEventKind.ctrlC) {
        continue;
      }
      final (TermEvent?, TermEvent?) look = (pointer.hovered, pointer.pressed);
      TermEvent? key;
      switch (event.kind) {
        case TermEventKind.mouseMove:
        case TermEventKind.mouseDown:
        case TermEventKind.mouseUp:
          key = pointer.follow(event);
        case TermEventKind.wheelUp:
        case TermEventKind.wheelDown:
        case TermEventKind.cursorReport:
        case TermEventKind.unknown:
          break;
        default:
          pointer.hovered = null;
          key = event;
      }
      if ((pointer.hovered, pointer.pressed) != look) draw();
      if (key != null) return key;
    }
  }
}

/// Reads a line in a card titled with its [prompt]. An answer [validate]
/// rejects stays in the field with the error under it.
String readLineCard(
  PromptDialog dialog,
  String prompt, {
  String initial = '',
  String? Function(String text)? validate,
  bool masked = false,
}) {
  final _PromptCard card = _PromptCard(dialog, const <PromptKey>[
    (key: 'Enter', label: 'Accept', event: TermEvent(TermEventKind.enter)),
    _back,
  ]);
  LineEditor shown = LineEditor()..set(initial);
  String? problem;
  void draw() {
    final MonitorTheme theme = MonitorTheme.cached;
    // A prompt too long for the border goes above the field instead.
    final int badge = switch (PromptLayer.place) {
      null => 0,
      final String place => Ansi.visibleLength(place) + 2,
    };
    final bool titled = Ansi.visibleLength(prompt) + badge <= card.width - 6;
    final int room = math.max(1, card.inner - 2);
    final ({String text, int back}) view = promptFieldView(
      shown.characters,
      cursor: shown.cursor,
      width: room,
      masked: masked,
    );
    final List<String> above = <String>[
      for (final String note in dialog.notes(card.columns))
        theme.paint(note, theme.text),
      if (!titled)
        for (final String row in PromptDialog.wrap(<String>[
          prompt,
        ], card.columns))
          theme.paint(row, '${theme.bold}${theme.textStrong}'),
    ];
    final String? error = problem;
    card.show(
      title: titled ? prompt : 'Input',
      content: <String>[
        ...above,
        '',
        theme.surface(
          ' ${Ansi.padVisible(view.text, room)} ',
          theme.selectionBar,
        ),
        error == null
            ? ''
            : theme.paint(
                Ansi.ellipsize(error, card.inner, theme.glyphs.ellipsis),
                theme.danger,
              ),
        '',
      ],
      cursorRow: above.length + 2,
      cursorColumn: 3 + Ansi.visibleLength(view.text) - view.back,
    );
  }

  return card.run(
    draw,
    () => readPromptLine(
      initial: initial,
      validate: validate,
      readEvent: () => card.read(draw),
      redraw: (LineEditor line, String? error) {
        shown = line;
        problem = error;
        draw();
      },
    ),
  );
}

/// Asks a yes or no question with two buttons, the default one marked.
bool readConfirmCard(
  PromptDialog dialog,
  String question, {
  required bool defaultValue,
  required bool destructive,
}) {
  const TermEvent yes = TermEvent(TermEventKind.char, char: 'y');
  const TermEvent no = TermEvent(TermEventKind.char, char: 'n');
  final _PromptCard card = _PromptCard(dialog, const <PromptKey>[_back]);
  bool marked = defaultValue;
  void draw() {
    final MonitorTheme theme = MonitorTheme.cached;
    if (card.pointer.hovered == yes) marked = true;
    if (card.pointer.hovered == no) marked = false;
    final List<String> notes = dialog.notes(card.columns);
    final List<String> asked = PromptDialog.wrap(<String>[
      question,
    ], card.columns);
    // Two borders, the gap over the buttons, and the buttons.
    final int least = notes.length + asked.length + 6;
    final bool roomy = card.lines >= least + 4;
    final int half = math.max(1, (card.inner - 2) ~/ 2);
    final List<String> left = renderChoiceButton(
      key: 'y',
      label: 'Yes',
      width: half,
      theme: theme,
      marked: marked,
      danger: destructive,
    );
    final List<String> right = renderChoiceButton(
      key: 'n',
      label: 'No',
      width: half,
      theme: theme,
      marked: !marked,
    );
    final List<String> above = <String>[
      if (roomy) '',
      for (final String note in notes) theme.paint(note, theme.text),
      if (roomy && notes.isNotEmpty) '',
      for (final String row in asked)
        theme.paint(row, '${theme.bold}${theme.textStrong}'),
      '',
    ];
    card.show(
      title: 'Confirm',
      emphasis: destructive ? PanelEmphasis.danger : PanelEmphasis.active,
      content: <String>[
        ...above,
        for (final (int index, String row) in left.indexed)
          '$row  ${right[index]}',
        if (roomy) '',
      ],
      areas: <PromptArea<TermEvent>>[
        for (int row = 0; row < left.length; row++) ...<PromptArea<TermEvent>>[
          (target: yes, row: above.length + 1 + row, start: 2, end: 2 + half),
          (
            target: no,
            row: above.length + 1 + row,
            start: 4 + half,
            end: 4 + 2 * half,
          ),
        ],
      ],
    );
  }

  return card.run(draw, () {
    while (true) {
      final TermEvent event = card.read(draw);
      switch (event.kind) {
        case TermEventKind.enter:
          return marked;
        case TermEventKind.escape || TermEventKind.ctrlC:
          throw const PromptBackNavigation();
        case TermEventKind.char:
          final String char = event.char.toLowerCase();
          if (char == 'y') return true;
          if (char == 'n') return false;
          continue;
        case TermEventKind.arrowLeft || TermEventKind.home:
          marked = true;
        case TermEventKind.arrowRight || TermEventKind.end:
          marked = false;
        case TermEventKind.tab ||
            TermEventKind.arrowUp ||
            TermEventKind.arrowDown:
          marked = !marked;
        default:
          continue;
      }
      draw();
    }
  });
}

/// Shows what a step reported until a key is pressed; Escape goes back.
void readResultCard(PromptDialog dialog) {
  final _PromptCard card = _PromptCard(dialog, const <PromptKey>[
    (key: 'Enter', label: 'Continue', event: TermEvent(TermEventKind.enter)),
    _back,
  ]);
  void draw() {
    final MonitorTheme theme = MonitorTheme.cached;
    card.show(
      title: 'Result',
      content: <String>[
        '',
        for (final String note in dialog.notes(card.columns))
          theme.paint(note, theme.text),
        '',
      ],
    );
  }

  card.run(draw, () {
    final TermEvent event = card.read(draw);
    if (event.kind == TermEventKind.escape ||
        event.kind == TermEventKind.ctrlC) {
      throw const PromptBackNavigation();
    }
  });
}
