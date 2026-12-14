/// Interactive UI facade for the wizard: styled output, prompts, and
/// shielded execution of background work.
library;

import 'dart:async';
import 'dart:io';

import 'prompt/flow_notice.dart';
import 'prompt/line_input.dart';
import 'prompt/menu.dart';
import 'prompt/prompt_layer.dart';
import 'terminal/panel.dart';
import 'terminal/ansi.dart';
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

  /// Ends a flow without a key press: [message] is shown on the dashboard
  /// the flow returns to.
  static void report(String message) => FlowNotice.post(message);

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

  static const List<String> _spinnerFrames = <String>[
    '⠋',
    '⠙',
    '⠹',
    '⠸',
    '⠼',
    '⠴',
    '⠦',
    '⠧',
    '⠇',
    '⠏',
  ];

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
    int frame = 0;
    final Timer timer = Timer.periodic(const Duration(milliseconds: 80), (
      Timer _,
    ) {
      final String glyph = _spinnerFrames[frame % _spinnerFrames.length];
      frame++;
      if (dialog != null) {
        dialog.draw(
          renderPanel(
            title: 'Working',
            width: PromptDialog.cardWidth(io.terminalColumns),
            theme: theme,
            content: ['', theme.paint('$glyph  $message', theme.accent), ''],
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

  /// Waits for any key (Enter/Space/click). Drains stale input first so a
  /// key pressed during preceding work cannot skip the pause.
  static Future<void> pause({
    String message = 'any key to continue · esc back',
  }) async {
    if (!hasTerminal) {
      return;
    }
    final TermIo io = TermIo.instance;
    io.drainInput();
    final String text = Ansi.clipVisible(message, io.terminalColumns - 4);
    final dialog = PromptLayer.current?.dialog();
    final popup = dialog != null && dialog.messages.isNotEmpty;
    if (!popup) stdout.write('   ${theme.paint(text, theme.muted)}');
    io.setRawMode(true);
    io.hideCursor();
    try {
      int columns = 0, lines = 0;
      while (true) {
        if (popup &&
            (columns != io.terminalColumns || lines != io.terminalLines)) {
          columns = io.terminalColumns;
          lines = io.terminalLines;
          dialog.draw(
            renderPanel(
              title: 'Result',
              theme: theme,
              width: PromptDialog.cardWidth(columns),
              content: [
                '',
                ...dialog.notes(columns),
                '',
                theme.paint(message, theme.muted),
              ],
            ),
          );
        }
        final event = popup
            ? io.readEventTimeout(const Duration(milliseconds: 200))
            : io.readEvent();
        if (event == null) continue;
        switch (event.kind) {
          case TermEventKind.ctrlC:
            io.restoreTerminal();
            stdout.writeln();
            exit(130);
          case TermEventKind.escape:
            if (!popup) stdout.write('\r${Ansi.eraseLine}');
            throw const PromptBackNavigation();
          case TermEventKind.mouseDown:
          case TermEventKind.wheelUp:
          case TermEventKind.wheelDown:
          case TermEventKind.unknown:
          case TermEventKind.cursorReport:
            continue;
          default:
            if (!popup) stdout.write('\r${Ansi.eraseLine}');
            return;
        }
      }
    } on TermInputUnavailable {
      // Leave raw mode before the newline: with OPOST off, "\n" does not
      // return the carriage and the next line starts mid-column.
      io.setRawMode(false);
      stdout.writeln();
    } finally {
      dialog?.close();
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

  /// Checkbox-style multi-select with explicit bulk controls.
  ///
  /// Enter or Space toggles an item. Select All and Deselect All are kept as
  /// ordinary mouse/keyboard-accessible rows, and Done returns the selected
  /// option indexes in source order.
  static Future<Set<int>> checklist(
    String title,
    List<String> options, {
    Set<int> initiallySelected = const <int>{},
  }) async {
    final Set<int> selected = <int>{
      for (final int index in initiallySelected)
        if (index >= 0 && index < options.length) index,
    };
    int initialIndex = 0;

    while (true) {
      final List<MenuEntry<int>> entries = <MenuEntry<int>>[
        for (int index = 0; index < options.length; index++)
          MenuEntry<int>(
            '${selected.contains(index) ? '[x]' : '[ ]'} ${options[index]}',
            value: index,
          ),
        const MenuEntry<int>.separator('selection'),
        const MenuEntry<int>('Select All', value: -1, shortcut: 'a'),
        const MenuEntry<int>('Deselect All', value: -2, shortcut: 'x'),
        const MenuEntry<int>('Done', value: -3, shortcut: 'd'),
      ];
      final int action = await menuSelect<int>(
        title,
        entries,
        initialIndex: initialIndex,
        echoSelection: false,
        hint: 'Space  Toggle    d  Done    Esc  Back',
        footer: '${selected.length} of ${options.length} selected',
        // Reopened after every toggle: keys typed meanwhile are meant for it.
        discardPendingInput: false,
        onActionKey: (String rawChar, MenuEntry<int> highlighted) =>
            rawChar == ' ' ? highlighted.value : null,
      );

      if (action == -3) {
        _inputAccepted(title, '${selected.length} selected');
        return Set<int>.unmodifiable(selected);
      }
      if (action == -1) {
        selected.addAll(<int>[
          for (int index = 0; index < options.length; index++) index,
        ]);
        initialIndex = options.length + 1;
        continue;
      }
      if (action == -2) {
        selected.clear();
        initialIndex = options.length + 2;
        continue;
      }
      if (action >= 0 && action < options.length) {
        selected.contains(action)
            ? selected.remove(action)
            : selected.add(action);
        initialIndex = action;
      }
    }
  }

  static String _inputPrompt(String message, {String? hint}) {
    final MonitorTheme theme = Ui.theme;
    final String hintPart = hint == null || hint.isEmpty
        ? ''
        : ' ${theme.paint('($hint)', theme.muted)}';
    return '${theme.paint('?', '${theme.bold}${theme.accent}')} '
        '${theme.paint(message, '${theme.bold}${theme.text}')}'
        '$hintPart ${theme.paint(theme.glyphs.selector, theme.accent)} ';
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

  /// Line input with optional default and validation. Escape goes back.
  static Future<String> input(
    String prompt, {
    String? defaultValue,
    bool Function(String)? validator,
    String? validationMessage,
  }) async {
    while (true) {
      String? raw;
      if (hasTerminal) {
        raw = _readTerminalLine(prompt, defaultValue: defaultValue);
      } else {
        stdout.write(
          defaultValue == null || defaultValue.isEmpty
              ? '$prompt: '
              : '$prompt [$defaultValue]: ',
        );
        try {
          raw = stdin.readLineSync();
        } catch (_) {
          raw = null;
        }
        if (raw == null) {
          throw PromptInputUnavailable(
            'stdin is not readable while waiting for input "$prompt"',
          );
        }
      }

      String value = raw.trim();
      if (value.isEmpty && defaultValue != null) {
        value = defaultValue;
      }
      if (validator == null || validator(value)) {
        if (hasTerminal) {
          _inputAccepted(prompt, value);
        }
        return value;
      }
      warn(validationMessage ?? 'Invalid input');
    }
  }

  /// Masked line input for secrets like PINs. Renders one '*' per character.
  /// Enter submits, Backspace deletes the last character, Escape backs out.
  static Future<String> secret(String prompt) async {
    if (!hasTerminal) {
      stdout.write('$prompt: ');
      try {
        final String? value = stdin.readLineSync();
        if (value != null) return value.trim();
      } catch (_) {
        throw PromptInputUnavailable(
          'stdin is not readable while waiting for "$prompt"',
        );
      }
      throw PromptInputUnavailable(
        'stdin is not readable while waiting for "$prompt"',
      );
    }

    final String value = _readTerminalLine(prompt, masked: true);
    _inputAccepted(prompt, '•' * value.runes.length);
    return value;
  }

  static String _readTerminalLine(
    String prompt, {
    String? defaultValue,
    bool masked = false,
  }) {
    final TermIo io = TermIo.instance;
    io.disableMouse();
    io.drainInput();
    final String hint = <String>[
      if (defaultValue != null && defaultValue.isNotEmpty) defaultValue,
      'esc back',
    ].join(' · ');
    final dialog = PromptLayer.current?.dialog(
      extra: [
        prompt,
        if (defaultValue != null && defaultValue.isNotEmpty)
          'Default  $defaultValue',
      ],
    );
    if (dialog != null) {
      io.setRawMode(true);
      int columns = 0, lines = 0;
      List<String> current = const [];
      int position = 0;
      void draw(List<String> characters, int cursor) {
        current = characters;
        position = cursor;
        columns = io.terminalColumns;
        lines = io.terminalLines;
        final width = PromptDialog.cardWidth(columns);
        final room = (width - 6).clamp(1, width);
        final view = promptFieldView(
          characters,
          cursor: cursor,
          width: room,
          masked: masked,
        );
        final notes = dialog.notes(columns);
        final field = theme.surface(
          ' ${Ansi.padVisible(view.text, room)} ',
          theme.selectionBar,
        );
        final card = renderPanel(
          title: masked ? 'Secure input' : 'Input',
          theme: theme,
          width: width,
          emphasis: PanelEmphasis.active,
          content: [
            ...notes,
            '',
            field,
            '',
            theme.paint('Enter  Accept    Esc  Back', theme.muted),
          ],
        );
        dialog.draw(
          card,
          cursorRow: notes.length + 2,
          cursorColumn: 3 + Ansi.visibleLength(view.text) - view.back,
        );
      }

      try {
        return readPromptLine(
          readEvent: () {
            while (true) {
              if (columns != io.terminalColumns || lines != io.terminalLines) {
                draw(current, position);
              }
              final event = io.readEventTimeout(
                const Duration(milliseconds: 200),
              );
              if (event == null) continue;
              if (columns != io.terminalColumns || lines != io.terminalLines) {
                draw(current, position);
              }
              if (!dialog.needsResize ||
                  event.kind == TermEventKind.escape ||
                  event.kind == TermEventKind.ctrlC) {
                return event;
              }
            }
          },
          redraw: draw,
          onInterrupt: () {
            io.restoreTerminal();
            exit(130);
          },
        );
      } on TermInputUnavailable {
        throw PromptInputUnavailable(
          'stdin is not readable while waiting for "$prompt"',
        );
      } finally {
        dialog.close();
        io.showCursor();
        io.setRawMode(false);
      }
    }
    // Keep the field on its own line. Long URLs and pasted keys scroll within
    // it instead of wrapping over the prompt or requiring cursor reports.
    stdout.writeln(_inputPrompt(prompt, hint: hint));
    io.setRawMode(true);
    io.showCursor();
    try {
      return readPromptLine(
        readEvent: io.readEvent,
        redraw: (List<String> characters, int cursor) {
          final ({String text, int back}) view = promptFieldView(
            characters,
            cursor: cursor,
            width: (io.terminalColumns - 4).clamp(1, 10000),
            masked: masked,
          );
          final field = '  ${view.text}';
          final padded = theme.panel.isEmpty
              ? field
              : Ansi.padVisible(
                  field,
                  (io.terminalColumns - 1).clamp(1, 10003),
                );
          final back =
              view.back +
              Ansi.visibleLength(padded) -
              Ansi.visibleLength(field);
          stdout.write(
            '\r${Ansi.eraseLine}${theme.surface(padded, theme.panel)}',
          );
          if (back > 0) stdout.write('\x1B[${back}D');
        },
        onInterrupt: () {
          io.restoreTerminal();
          stdout.writeln();
          exit(130);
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

    final layer = PromptLayer.current;
    if (layer != null &&
        layer.dialog(extra: [prompt], consume: false) != null) {
      layer.note(prompt);
      final answer = await menuSelect<bool>(
        destructive ? 'Confirm action' : 'Confirm',
        [
          MenuEntry(
            'Yes',
            value: true,
            shortcut: 'y',
            labelColor: destructive ? theme.crit : null,
          ),
          const MenuEntry('No', value: false, shortcut: 'n'),
        ],
        echoSelection: false,
        initialIndex: defaultValue ? 0 : 1,
      );
      _inputAccepted(
        prompt,
        answer ? 'yes' : 'no',
        valueTone: answer ? theme.ok : theme.faint,
      );
      return answer;
    }
    layer?.clear();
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
            io.setRawMode(false);
            stdout.write(erase);
            throw const PromptBackNavigation();
          case TermEventKind.ctrlC:
            io.restoreTerminal();
            stdout.writeln();
            exit(130);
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
