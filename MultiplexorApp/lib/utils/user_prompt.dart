/// Interactive UI facade for the wizard: styled output, prompts, and
/// shielded execution of background work.
library;

import 'dart:async';
import 'dart:io';

import 'prompt/flow_notice.dart';
import 'prompt/line_editor.dart';
import 'prompt/line_input.dart';
import 'prompt/menu.dart';
import 'prompt/prompt_card.dart';
import 'prompt/prompt_layer.dart';
import 'terminal/ansi.dart';
import 'terminal/button.dart';
import 'terminal/panel.dart';
import 'terminal/term_events.dart';
import 'terminal/term_io.dart';
import 'terminal/theme.dart';

export 'prompt/flow_notice.dart';
export 'prompt/menu.dart';
export 'terminal/ansi.dart';
export 'terminal/term_io.dart';

class Ui {
  Ui._();

  /// The theme every prompt and menu renders with: [MonitorTheme.cached],
  /// surfaced here so callers of this facade have one place to look.
  static MonitorTheme get theme => MonitorTheme.cached;

  /// Pins [theme] to a fixed value, or restores detection when set to null.
  /// For tests: production code only reads [theme].
  static set themeOverride(MonitorTheme? value) =>
      MonitorTheme.cachedOverride = value;

  static bool get hasTerminal => TermIo.instance.hasTerminal;

  static void clearScreen() {
    PromptLayer.current?.clear();
    stdout.write('\x1B[2J\x1B[0;0H');
  }

  /// Preserve explanatory text and warnings when the next prompt opens.
  static void contextLine(String text) {
    PromptLayer.current?.note(text);
    stdout.writeln(text);
  }

  /// Use the same Ice wordmark and quiet rule as the dashboard.
  static void appHeader(String brand, List<String> facts) {
    final String left =
        '  ${theme.paint(brand, '${theme.bold}${theme.accent}')}';
    final String right = facts
        .where((String fact) => fact.isNotEmpty)
        .map((String fact) => theme.paint(fact, theme.muted))
        .join(theme.paint(theme.glyphs.isAscii ? ' / ' : '  ·  ', theme.frame));
    contextLine(
      Ansi.clipVisible('$left   $right', TermIo.instance.terminalColumns - 1),
    );
    rule();
  }

  static void rule() {
    // At most one column short of the terminal, so it never wraps.
    final int width = TermIo.instance.terminalColumns.clamp(2, 100);
    stdout.writeln(
      ' ${theme.paint(theme.glyphs.frameH * (width - 2), theme.divider)}',
    );
  }

  static void keyValue(String key, String value) {
    contextLine(
      '   ${theme.paint(Ansi.padVisible(key, 14), theme.muted)} $value',
    );
  }

  static void blank() => contextLine('');

  static void success(String message) {
    contextLine(' ${theme.paint(theme.glyphs.check, theme.ok)} $message');
  }

  static void info(String message) {
    contextLine(
      ' ${theme.paint(theme.glyphs.bulletOn, theme.accent)} $message',
    );
  }

  static void warn(String message) {
    contextLine(' ${theme.paint('!', '${theme.warn}${theme.bold}')} $message');
  }

  static void error(String message) {
    contextLine(
      ' ${theme.paint(theme.glyphs.isAscii ? 'x' : '✖', '${theme.crit}${theme.bold}')} $message',
    );
  }

  static void note(String message) {
    contextLine('   ${theme.paint(message, theme.muted)}');
  }

  /// Ends a step without a key press: [message] is shown by the menu or the
  /// dashboard the flow returns to.
  static void report(String message) {
    final String? place = PromptLayer.place;
    if (place != null && !message.contains(place)) {
      message = '$place · $message';
    }
    PromptLayer.current?.note(message);
    FlowNotice.post(message);
  }

  /// Opens [menu] and runs [act] on its answer. Backing out of a prompt inside
  /// [act] opens the menu again; backing out of the menu itself leaves.
  static Future<R> branch<T, R>(
    Future<T> Function() menu,
    Future<R> Function(T choice) act,
  ) async {
    while (true) {
      final T choice = await menu();
      try {
        return await act(choice);
      } on PromptBackNavigation {
        continue;
      }
    }
  }

  /// Runs what one row of a menu does. Backing out of a prompt inside it
  /// returns null, so the menu can open again instead of the flow ending.
  static Future<T?> step<T>(Future<T> Function() flow) async {
    try {
      return await flow();
    } on PromptBackNavigation {
      return null;
    }
  }

  /// Announces a long-running step before streamed command output.
  static void doing(String message) {
    stdout.writeln(
      ' ${theme.paint(theme.glyphs.selector, theme.accent)} ${theme.paint(message, theme.bold)}',
    );
  }

  /// Runs background work with keyboard echo off, then discards any
  /// keystrokes typed while it ran.
  static Future<T> shielded<T>(Future<T> Function() operation) {
    return TermIo.instance.shielded(operation);
  }

  static List<String> get _spinnerFrames =>
      (theme.glyphs.isAscii ? r'|/-\' : '⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏').split('');

  /// Runs silent background work shielded while animating a spinner next to
  /// [message]. Only for operations that do not write to stdout themselves
  /// (captured commands); every frame is carriage-anchored and the line is
  /// erased before returning, so it is safe in raw and cooked mode alike.
  static Future<T> spin<T>(
    String message,
    Future<T> Function() operation,
  ) async {
    if (!hasTerminal) {
      return shielded(operation);
    }
    final TermIo io = TermIo.instance;
    final dialog = PromptLayer.current?.dialog(consume: false);
    io.hideCursor();
    final List<String> frames = _spinnerFrames;
    int frame = 0;
    final Timer timer = Timer.periodic(const Duration(milliseconds: 80), (
      Timer _,
    ) {
      final String glyph = frames[frame % frames.length];
      frame++;
      if (dialog != null) {
        dialog.draw(
          renderPanel(
            title: 'Working',
            badge: PromptLayer.place,
            styledBadge: PromptLayer.placeBadge(theme),
            width: PromptDialog.cardWidth(io.terminalColumns),
            theme: theme,
            emphasis: PanelEmphasis.active,
            content: <String>[
              '',
              '${theme.paint(glyph, theme.accent)}  '
                  '${theme.paint(message, theme.text)}',
              '',
            ],
          ),
        );
        return;
      }
      // A wrapped frame would leave its first row behind on every tick.
      final String text = Ansi.clipVisible(message, io.terminalColumns - 4);
      stdout.write(
        '\r${Ansi.eraseLine} ${theme.paint(glyph, theme.accent)} '
        '${theme.paint(text, theme.muted)}',
      );
    });
    try {
      return await shielded(operation);
    } finally {
      timer.cancel();
      if (dialog != null) {
        dialog.close();
      } else {
        stdout.write('\r${Ansi.eraseLine}');
      }
      io.showCursor();
    }
  }

  /// Waits for any key. Drains stale input first so a key pressed during
  /// preceding work cannot skip the pause.
  static Future<void> pause() async {
    if (!hasTerminal) {
      return;
    }
    final PromptDialog? dialog = PromptLayer.current?.dialog();
    if (dialog != null && dialog.messages.isNotEmpty) {
      try {
        readResultCard(dialog);
      } on TermInputUnavailable {
        return;
      }
      return;
    }
    final TermIo io = TermIo.instance;
    io.drainInput();
    final String keys = renderKeyHints(
      const <(String, String)>[('Enter', 'Continue'), ('Esc', 'Back')],
      io.terminalColumns - 4,
      theme,
      gap: '   ',
    );
    stdout.write('   $keys');
    io.setRawMode(true);
    io.hideCursor();
    try {
      while (true) {
        final TermEvent event = io.readEvent();
        switch (event.kind) {
          case TermEventKind.ctrlC:
          case TermEventKind.escape:
            stdout.write('\r${Ansi.eraseLine}');
            throw const PromptBackNavigation();
          case TermEventKind.mouseDown:
          case TermEventKind.mouseUp:
          case TermEventKind.mouseMove:
          case TermEventKind.wheelUp:
          case TermEventKind.wheelDown:
          case TermEventKind.unknown:
          case TermEventKind.cursorReport:
            continue;
          default:
            stdout.write('\r${Ansi.eraseLine}');
            return;
        }
      }
    } on TermInputUnavailable {
      // Leave raw mode before the newline: with OPOST off, "\n" does not
      // return the carriage and the next line starts mid-column.
      io.setRawMode(false);
      stdout.writeln();
    } finally {
      io.showCursor();
      io.setRawMode(false);
    }
  }

  /// Single-select menu over plain string options; returns the index.
  static Future<int> choose(
    String title,
    List<String> options, {
    int initialIndex = 0,
  }) {
    final List<MenuEntry<int>> entries = <MenuEntry<int>>[
      for (int i = 0; i < options.length; i++)
        MenuEntry<int>(options[i], value: i),
    ];
    return menuSelect<int>(title, entries, initialIndex: initialIndex);
  }

  /// Single-select menu over plain string options; returns the option.
  static Future<String> pick(
    String title,
    List<String> options, {
    int initialIndex = 0,
  }) async {
    final int index = await choose(title, options, initialIndex: initialIndex);
    return options[index];
  }

  /// Checkbox-style multi-select: Space or a click toggles a row, `a` toggles
  /// every row in view and Enter accepts. Returns the checked option indexes.
  static Future<Set<int>> checklist(
    String title,
    List<String> options, {
    Set<int> initiallySelected = const <int>{},
  }) async {
    const int done = -1;
    final Set<int> selected = <int>{
      for (final int index in initiallySelected)
        if (index >= 0 && index < options.length) index,
    };
    void toggle(int index) {
      if (!selected.remove(index)) selected.add(index);
    }

    List<MenuEntry<int>> entries() => <MenuEntry<int>>[
      for (final (int index, String option) in options.indexed)
        MenuEntry<int>(option, value: index, checked: selected.contains(index)),
      // Piped input has no Enter key of its own to finish with.
      if (!hasTerminal) const MenuEntry<int>('Done', value: done),
    ];
    String footer() => '${selected.length} of ${options.length} selected';

    while (true) {
      final int answer = await menuSelect<int>(
        title,
        entries(),
        echoSelection: false,
        acceptLabel: 'Done',
        keys: const <MenuKey>[
          (char: ' ', key: 'Space', label: 'Toggle'),
          (char: 'a', key: 'a', label: 'All'),
        ],
        footer: footer(),
        onKey: (String key, int index, List<int> listed) {
          if (key == ' ') {
            toggle(index);
          } else if (key.toLowerCase() == 'a') {
            if (selected.containsAll(listed)) {
              selected.removeAll(listed);
            } else {
              selected.addAll(listed);
            }
          } else {
            return null;
          }
          return (entries: entries(), footer: footer());
        },
      );
      if (hasTerminal || answer == done) break;
      toggle(answer);
    }
    _inputAccepted(title, '${selected.length} selected');
    return Set<int>.unmodifiable(selected);
  }

  static String _inputPrompt(String message) {
    final MonitorTheme theme = Ui.theme;
    return '${theme.paint('?', '${theme.bold}${theme.accent}')} '
        '${theme.paint(message, '${theme.bold}${theme.text}')} '
        '${theme.paint('(esc back)', theme.muted)} '
        '${theme.paint(theme.glyphs.selector, theme.accent)} ';
  }

  static void _inputAccepted(
    String message,
    String value, {
    String? valueTone,
  }) {
    stdout.writeln(
      renderPromptResult(
        prompt: message,
        value: value,
        theme: theme,
        valueTone: valueTone,
      ),
    );
  }

  /// Line input that opens with [initialValue] in the field, ready to edit or
  /// clear. An answer [validator] rejects stays in the field with
  /// [validationMessage] under it. Escape goes back.
  static Future<String> input(
    String prompt, {
    String initialValue = '',
    bool Function(String)? validator,
    String? validationMessage,
  }) async {
    if (hasTerminal) {
      final String value = _readTerminalLine(
        prompt,
        initial: initialValue,
        validate: _lineValidator(validator, validationMessage),
      ).trim();
      _inputAccepted(prompt, value);
      return value;
    }
    while (true) {
      stdout.write(
        initialValue.isEmpty ? '$prompt: ' : '$prompt [$initialValue]: ',
      );
      final String typed = _readPipedLine(prompt).trim();
      final String value = typed.isEmpty ? initialValue : typed;
      if (validator == null || validator(value)) return value;
      warn(validationMessage ?? 'Invalid input');
    }
  }

  /// Masked line input for secrets like PINs. Renders one '*' per character.
  static Future<String> secret(
    String prompt, {
    bool Function(String)? validator,
    String? validationMessage,
  }) async {
    if (hasTerminal) {
      final String value = _readTerminalLine(
        prompt,
        masked: true,
        validate: _lineValidator(validator, validationMessage),
      ).trim();
      _inputAccepted(prompt, '•' * value.runes.length);
      return value;
    }
    while (true) {
      stdout.write('$prompt: ');
      final String value = _readPipedLine(prompt).trim();
      if (validator == null || validator(value)) return value;
      warn(validationMessage ?? 'Invalid input');
    }
  }

  static String? Function(String)? _lineValidator(
    bool Function(String)? validator,
    String? message,
  ) => validator == null
      ? null
      : (String text) =>
            validator(text.trim()) ? null : message ?? 'Invalid input';

  static String _readPipedLine(String prompt) {
    String? line;
    try {
      line = stdin.readLineSync();
    } on Exception {
      line = null;
    }
    if (line == null) {
      throw PromptInputUnavailable(
        'stdin is not readable while waiting for "$prompt"',
      );
    }
    return line;
  }

  static String _readTerminalLine(
    String prompt, {
    String initial = '',
    String? Function(String)? validate,
    bool masked = false,
  }) {
    final PromptDialog? dialog = PromptLayer.current?.dialog(question: prompt);
    if (dialog != null) {
      try {
        return readLineCard(
          dialog,
          prompt,
          initial: initial,
          validate: validate,
          masked: masked,
        );
      } on TermInputUnavailable {
        throw PromptInputUnavailable(
          'stdin is not readable while waiting for "$prompt"',
        );
      }
    }
    final TermIo io = TermIo.instance;
    io.disableMouse();
    io.drainInput();
    // Keep the field on its own line. Long URLs and pasted keys scroll within
    // it instead of wrapping over the prompt or requiring cursor reports.
    stdout.writeln(_inputPrompt(prompt));
    io.setRawMode(true);
    io.showCursor();
    try {
      return readPromptLine(
        initial: initial,
        validate: validate,
        readEvent: io.readEvent,
        redraw: (LineEditor line, String? error) {
          if (error != null) {
            stdout.write(
              '\r${Ansi.eraseLine}  ${theme.paint(error, theme.danger)}\r\n',
            );
          }
          final ({String text, int back}) view = promptFieldView(
            line.characters,
            cursor: line.cursor,
            width: (io.terminalColumns - 4).clamp(1, 10000),
            masked: masked,
          );
          final String field = '  ${view.text}';
          final String padded = theme.panel.isEmpty
              ? field
              : Ansi.padVisible(
                  field,
                  (io.terminalColumns - 1).clamp(1, 10003),
                );
          final int back =
              view.back +
              Ansi.visibleLength(padded) -
              Ansi.visibleLength(field);
          stdout.write(
            '\r${Ansi.eraseLine}${theme.surface(padded, theme.panel)}',
          );
          if (back > 0) stdout.write('\x1B[${back}D');
        },
      );
    } on TermInputUnavailable {
      throw PromptInputUnavailable(
        'stdin is not readable while waiting for "$prompt"',
      );
    } finally {
      io.showCursor();
      io.setRawMode(false);
      stdout.write('\r${Ansi.eraseLine}');
    }
  }

  /// Single-key confirmation: y/n, Enter accepts the configured default,
  /// Esc backs out. Confirming an action defaults to yes; [defaultValue] is
  /// for optional extras the user opts into. A [destructive] prompt paints
  /// its default in the crit tone.
  static Future<bool> confirm(
    String prompt, {
    bool defaultValue = true,
    bool destructive = false,
  }) async {
    final String hint = defaultValue ? 'Y/n' : 'y/N';
    if (!hasTerminal) {
      stdout.write('$prompt [$hint]: ');
      final String? raw = stdin.readLineSync();
      if (raw == null) {
        throw PromptInputUnavailable(
          'stdin is not readable while waiting for confirmation "$prompt"',
        );
      }
      final String value = raw.trim().toLowerCase();
      if (value.isEmpty) {
        return defaultValue;
      }
      return value == 'y' || value == 'yes';
    }

    final PromptDialog? dialog = PromptLayer.current?.dialog(question: prompt);
    if (dialog != null) {
      final bool answer;
      try {
        answer = readConfirmCard(
          dialog,
          prompt,
          defaultValue: defaultValue,
          destructive: destructive,
        );
      } on TermInputUnavailable {
        throw PromptInputUnavailable(
          'stdin is not readable while waiting for confirmation "$prompt"',
        );
      }
      _inputAccepted(
        prompt,
        answer ? 'yes' : 'no',
        valueTone: answer ? theme.ok : theme.faint,
      );
      return answer;
    }
    final TermIo io = TermIo.instance;
    io.drainInput();
    // Button-style chips: the default answer is a filled key, the other
    // faint. A destructive prompt fills its default in the crit tone so it
    // never reads like an ordinary default. A colorless terminal gets neither
    // the fill nor the tone, so the chips fall back to their bare `Y`/`n`
    // text.
    final String fill = theme.depth == ColorDepth.none ? '' : Ansi.inverse;
    final String chosen = theme.paint(
      defaultValue ? ' Y ' : ' N ',
      destructive ? '$fill${theme.crit}' : theme.primaryButton,
    );
    final String other = theme.paint(defaultValue ? ' n ' : ' y ', theme.faint);
    final String chips = defaultValue ? '$chosen $other' : '$other $chosen';
    final String question =
        '${theme.paint('?', '${theme.bold}${theme.accent}')} '
        '${theme.paint(prompt, '${theme.bold}${theme.text}')} '
        '$chips ${theme.paint('(esc back) ${theme.glyphs.selector}', theme.muted)} ';
    stdout.write(question);
    // On a narrow terminal the question wraps, and erasing only the cursor's
    // row would leave its head above the answer.
    final String erase = Ansi.eraseWrapped(
      Ansi.visibleLength(question),
      io.terminalColumns,
    );
    io.setRawMode(true);

    // Leave raw mode before echoing the answer: with OPOST off, "\n" does
    // not return the carriage and every following line starts mid-column
    // (the stair-step bug).
    bool finish(bool value) {
      io.setRawMode(false);
      stdout.write(erase);
      _inputAccepted(
        prompt,
        value ? 'yes' : 'no',
        valueTone: value ? theme.ok : theme.faint,
      );
      return value;
    }

    try {
      while (true) {
        final TermEvent event = io.readEvent();
        switch (event.kind) {
          case TermEventKind.enter:
            return finish(defaultValue);
          case TermEventKind.escape:
          case TermEventKind.ctrlC:
            io.setRawMode(false);
            stdout.write(erase);
            throw const PromptBackNavigation();
          case TermEventKind.char:
            final String char = event.char.toLowerCase();
            if (char == 'y') {
              return finish(true);
            }
            if (char == 'n') {
              return finish(false);
            }
            break;
          default:
            break;
        }
      }
    } on TermInputUnavailable {
      throw PromptInputUnavailable(
        'stdin is not readable while waiting for confirmation "$prompt"',
      );
    } finally {
      io.setRawMode(false);
    }
  }
}
