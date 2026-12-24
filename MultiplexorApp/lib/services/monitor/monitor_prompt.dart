/// The line at the bottom of the dashboard: server commands, `/` commands,
/// the console search and the list filter are all typed into it.
library;

import '../../utils/prompt/line_editor.dart';
import '../../utils/terminal/term_events.dart';
import '../minecraft_console_completion.dart';
import 'monitor_slash.dart';

enum PromptMode { console, slash, find, filter }

/// What a key did to the prompt.
enum PromptEvent {
  /// Nothing the prompt knows; the key means something to the dashboard.
  ignored,
  handled,

  /// The text changed; a search or filter follows it as it is typed.
  changed,
  submitted,
  closed,
}

final class MonitorPrompt {
  final LineEditor editor = LineEditor();

  /// Null while the prompt has no focus and keys are dashboard shortcuts.
  PromptMode? get mode => _mode;
  PromptMode? _mode;

  /// The mode a `/` command returns to when it is dropped.
  PromptMode? _under;

  String get text => editor.text;
  bool get active => _mode != null;

  /// Fills [suggestions] for a `/` command.
  List<SlashSuggestion> Function(String text)? suggest;

  /// Completes server commands and player names.
  MinecraftConsoleCompletion? completion;

  List<SlashSuggestion> suggestions = const <SlashSuggestion>[];
  int suggestion = 0;

  /// Commands sent from here, oldest first.
  List<String> history = <String>[];
  static const int _historyLimit = 200;
  int? _recalled;
  String _draft = '';

  /// The last submitted text, once [handle] returned
  /// [PromptEvent.submitted].
  String submitted = '';

  void open(PromptMode mode, {String text = ''}) {
    if (mode == PromptMode.slash && _mode != PromptMode.slash) _under = _mode;
    if (mode != PromptMode.slash) _under = null;
    _mode = mode;
    _recalled = null;
    editor.set(text);
    _changed();
  }

  void close() {
    _mode = null;
    _under = null;
    _recalled = null;
    editor.clear();
    suggestions = const <SlashSuggestion>[];
  }

  /// Back to the server command line a `/` command was typed over, or shut.
  void _drop() {
    final PromptMode? under = _under;
    if (_mode == PromptMode.slash && under != null) {
      open(under);
    } else {
      close();
    }
  }

  void _changed() {
    suggestion = 0;
    suggestions = _mode == PromptMode.slash
        ? suggest?.call(text) ?? const <SlashSuggestion>[]
        : const <SlashSuggestion>[];
  }

  /// The rest of a likely command, drawn faint after the caret.
  String get ghost {
    if (_mode == PromptMode.slash) {
      if (suggestions.isEmpty) return '';
      final String full = suggestions[suggestion].text;
      return full.length > text.length &&
              full.toLowerCase().startsWith(text.toLowerCase())
          ? full.substring(text.length)
          : '';
    }
    if (_mode != PromptMode.console ||
        text.isEmpty ||
        editor.cursor != editor.characters.length) {
      return '';
    }
    for (final String past in history.reversed) {
      if (past.length > text.length && past.startsWith(text)) {
        return past.substring(text.length);
      }
    }
    final ConsoleCompletionPlan? plan = completion?.plan(text, editor.cursor);
    if (plan == null || plan.matches.isEmpty || plan.typedPrefix.isEmpty) {
      return '';
    }
    return plan.matches.first.substring(plan.typedPrefix.length);
  }

  PromptEvent handle(TermEvent event) {
    final PromptMode? mode = _mode;
    if (mode == null) return PromptEvent.ignored;
    final bool empty = text.isEmpty;
    switch (event.kind) {
      case TermEventKind.escape:
        if (mode == PromptMode.console && !empty) {
          editor.clear();
          _recalled = null;
          return PromptEvent.changed;
        }
        final bool under = _under != null;
        _drop();
        return under ? PromptEvent.handled : PromptEvent.closed;
      case TermEventKind.ctrlC:
        if (empty) {
          close();
          return PromptEvent.closed;
        }
        final bool slash = mode == PromptMode.slash;
        if (slash) {
          _drop();
          return active ? PromptEvent.handled : PromptEvent.closed;
        }
        editor.clear();
        _recalled = null;
        return PromptEvent.changed;
      case TermEventKind.enter:
        return _submit(mode);
      case TermEventKind.tab:
        return _tab(mode, back: event.shift);
      case TermEventKind.arrowUp when !event.shift && !event.alt:
        return _vertical(mode, -1);
      case TermEventKind.arrowDown when !event.shift && !event.alt:
        return _vertical(mode, 1);
      case TermEventKind.arrowRight:
        final String rest = ghost;
        if (rest.isNotEmpty && editor.cursor == editor.characters.length) {
          return _tab(mode, back: false);
        }
        editor.handle(event);
        return PromptEvent.handled;
      case TermEventKind.arrowLeft:
        if (empty && mode == PromptMode.console) return PromptEvent.ignored;
        editor.handle(event);
        return PromptEvent.handled;
      case TermEventKind.home || TermEventKind.end:
        if (empty || event.shift) return PromptEvent.ignored;
        editor.handle(event);
        return PromptEvent.handled;
      case TermEventKind.backspace || TermEventKind.delete:
        if (empty || mode == PromptMode.slash && text == '/') {
          if (mode == PromptMode.console) return PromptEvent.handled;
          final bool under = _under != null;
          _drop();
          return under ? PromptEvent.handled : PromptEvent.closed;
        }
        editor.handle(event);
      case TermEventKind.control:
        if (!_control(event.char)) return PromptEvent.ignored;
      case TermEventKind.paste:
        // A pasted block becomes one line: only Enter sends.
        editor.insert(
          event.char.trimRight().replaceAll(RegExp(r'[\x00-\x1f\x7f]+'), ' '),
        );
      case TermEventKind.char:
        if (empty && event.char == '/' && mode == PromptMode.console) {
          open(PromptMode.slash, text: '/');
          return PromptEvent.handled;
        }
        editor.handle(event);
      default:
        return PromptEvent.ignored;
    }
    _recalled = null;
    _changed();
    return PromptEvent.changed;
  }

  bool _control(String letter) {
    switch (letter) {
      case 'a':
        editor.cursor = 0;
      case 'e':
        editor.cursor = editor.characters.length;
      case 'u':
        editor.characters.removeRange(0, editor.cursor);
        editor.cursor = 0;
      case 'w':
        editor.handle(const TermEvent(TermEventKind.backspace, alt: true));
      default:
        return false;
    }
    return true;
  }

  PromptEvent _submit(PromptMode mode) {
    if (mode == PromptMode.slash && suggestions.isNotEmpty) {
      final SlashSuggestion choice = suggestions[suggestion];
      // A finished word stands; anything else means the marked row.
      if (!_finished(choice) && !_forServer(choice)) editor.set(choice.text);
    }
    submitted = text;
    if (mode == PromptMode.console) {
      if (submitted.trim().isEmpty) return PromptEvent.handled;
      remember(submitted);
      editor.clear();
      _recalled = null;
    } else if (mode == PromptMode.slash) {
      _drop();
    }
    return PromptEvent.submitted;
  }

  bool _finished(SlashSuggestion choice) {
    if (suggestion != 0) return false;
    if (text.endsWith(' ')) return true;
    final int start = text.lastIndexOf(' ') + 1;
    final String word = text.substring(start);
    if (start == 0) {
      return SlashCommand.named(word.replaceFirst('/', '')) != null;
    }
    return word.contains('*') || word.toLowerCase() == choice.label;
  }

  /// Typed into a server console, `/list` and `/op` are the server's.
  bool _forServer(SlashSuggestion choice) =>
      _under == PromptMode.console &&
      suggestion == 0 &&
      (completion?.knows(text.substring(1)) == true ||
          !choice.text.startsWith(text.toLowerCase()));

  void remember(String command) {
    history
      ..remove(command)
      ..add(command);
    if (history.length > _historyLimit) history.removeAt(0);
  }

  PromptEvent _tab(PromptMode mode, {required bool back}) {
    if (mode == PromptMode.slash) {
      if (suggestions.isEmpty) return PromptEvent.handled;
      final SlashSuggestion choice = suggestions[suggestion];
      final SlashCommand? command = parseSlash(choice.text).command;
      final bool more =
          command != null && command.argument != SlashArgument.none;
      editor.set(more ? '${choice.text} ' : choice.text);
      _changed();
      return PromptEvent.changed;
    }
    if (mode != PromptMode.console || text.isEmpty || back) {
      return PromptEvent.ignored;
    }
    final String rest = ghost;
    if (rest.isNotEmpty) editor.insert(rest);
    return PromptEvent.changed;
  }

  PromptEvent _vertical(PromptMode mode, int step) {
    if (mode == PromptMode.slash) {
      if (suggestions.isNotEmpty) {
        suggestion = (suggestion + step) % suggestions.length;
      }
      return PromptEvent.handled;
    }
    if (mode != PromptMode.console || history.isEmpty) {
      return PromptEvent.ignored;
    }
    final int? recalled = _recalled;
    if (recalled == null) {
      if (step > 0) return PromptEvent.handled;
      _draft = text;
      _recalled = history.length - 1;
    } else {
      final int next = recalled + step;
      if (next >= history.length) {
        _recalled = null;
        editor.set(_draft);
        return PromptEvent.handled;
      }
      _recalled = next < 0 ? 0 : next;
    }
    editor.set(history[_recalled!]);
    return PromptEvent.handled;
  }
}
