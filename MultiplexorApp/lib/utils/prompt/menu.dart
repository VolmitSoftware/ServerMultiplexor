import 'dart:io';
import 'dart:math' as math;

import '../terminal/ansi.dart';
import '../terminal/button.dart';
import '../terminal/panel.dart';
import '../terminal/tab_bar.dart';
import '../terminal/term_events.dart';
import '../terminal/term_io.dart';
import '../terminal/theme.dart';
import 'inline_frame.dart';
import 'line_editor.dart';
import 'line_input.dart';
import 'prompt_layer.dart';
import 'prompt_pointer.dart';

part 'menu_layout.dart';
part 'menu_list.dart';

/// Thrown when the user backs out of a prompt with Escape or Ctrl-C.
class PromptBackNavigation implements Exception {
  const PromptBackNavigation();

  @override
  String toString() => 'Prompt cancelled';
}

/// Thrown when stdin stops being readable mid-prompt.
class PromptInputUnavailable implements Exception {
  PromptInputUnavailable(this.message);

  final String message;

  @override
  String toString() => message;
}

/// One row in an interactive menu.
class MenuEntry<T> {
  const MenuEntry(
    this.label, {
    this.value,
    this.detail,
    this.badge,
    this.badgeColor,
    this.shortcut,
    this.labelColor,
    this.checked,
    this.isSeparator = false,
  });

  /// A non-selectable divider. With a [label] it starts a titled section,
  /// which becomes a tab when the menu has more than one; without, it is a
  /// horizontal rule.
  const MenuEntry.separator([String label = ''])
    : this(label, isSeparator: true);

  final String label;
  final T? value;

  /// Dim supplemental text rendered after the label.
  final String? detail;

  /// Short colored state chip rendered between label and detail.
  final String? badge;
  final String? badgeColor;

  /// Single-character hotkey that activates this entry directly.
  final String? shortcut;

  /// ANSI code applied to the label (e.g. red for destructive actions).
  /// Also used, bolded, when the entry is selected.
  final String? labelColor;

  /// The state of a checkbox before the label, null for none.
  final bool? checked;
  final bool isSeparator;

  bool get selectable => !isSeparator;
}

/// Replacement content for an open menu, from its onKey callback: the same
/// rows with new text, and the footer to show under them.
typedef MenuUpdate<T> = ({List<MenuEntry<T>> entries, String? footer});

/// A key of a menu beyond moving and choosing: the [char] it sends, and how
/// its chip names it.
typedef MenuKey = ({String char, String key, String label});

/// Interactive menu with keyboard and mouse support.
///
/// Keys: arrows and the wheel move, PageUp/PageDown move a screen, Enter
/// activates, Escape and Ctrl-C go back, digits jump, shortcut letters activate
/// their entry directly, Ctrl+L repaints. Left, Right and Tab change tabs in a
/// menu whose entries have titled sections. `/` filters a long menu; one
/// without shortcuts filters on any typed character. The pointer selects the
/// entry it is over, and a click activates it.
///
/// [onKey] sees each typed character first, with the selected entry and every
/// entry in view, and returns the redrawn menu when it used the key; [keys]
/// are the ones it wants shown. While the filter is open it is only offered
/// the space. A click on an entry is offered to it as a space before it
/// activates the entry. [acceptLabel] names what Enter does.
///
/// A menu taller than the terminal shows a window of entries around the
/// selection with "more" markers at the cut edges. Keys typed before the menu
/// opened (the rest of a multi-line paste) are discarded unless
/// [discardPendingInput] is false.
Future<T> menuSelect<T>(
  String title,
  List<MenuEntry<T>> entries, {
  int initialIndex = 0,
  bool echoSelection = true,
  String acceptLabel = 'Select',
  List<MenuKey> keys = const <MenuKey>[],
  String? footer,
  MenuUpdate<T>? Function(String key, int index, List<int> listed)? onKey,
  bool discardPendingInput = true,
}) async {
  if (!entries.any((MenuEntry<T> entry) => entry.selectable)) {
    throw StateError('Menu "$title" requires at least one selectable entry.');
  }
  if (!TermIo.instance.hasTerminal) return _menuLineFallback(title, entries);
  final MenuEntry<T> chosen = _OpenMenu<T>(
    title: title,
    list: MenuList<T>(
      entries,
      initialIndex: initialIndex,
      keysTaken: onKey != null,
    ),
    acceptLabel: acceptLabel,
    keys: keys,
    footer: footer,
    onKey: onKey,
  ).run(discardPendingInput: discardPendingInput);
  if (echoSelection) {
    stdout.writeln(
      renderPromptResult(
        prompt: title,
        value: chosen.label,
        theme: MonitorTheme.cached,
      ),
    );
  }
  return chosen.value as T;
}

/// A menu on screen, in a dialog over the dashboard or inline in the
/// scrollback.
class _OpenMenu<T> {
  _OpenMenu({
    required this.title,
    required this.list,
    required this.acceptLabel,
    required this.keys,
    required this.footer,
    required this.onKey,
  });

  final String title;
  final MenuList<T> list;
  final String acceptLabel;
  final List<MenuKey> keys;
  final MenuUpdate<T>? Function(String key, int index, List<int> listed)? onKey;
  String? footer;

  final TermIo _io = TermIo.instance;
  final PromptDialog? _dialog = PromptLayer.current?.dialog();
  final InlineFrame _inline = InlineFrame();
  final PromptPointer<MenuTarget> _pointer = PromptPointer<MenuTarget>();

  // Terminal geometry the last draw was made for.
  int _columns = 0;
  int _lines = 0;

  /// The entries the last draw showed, and where the next one scrolls from:
  /// null centers the selection.
  MenuWindow _window = const MenuWindow.all(0);
  int? _windowStart;

  bool _pressedOutside = false;
  bool _updated = false;

  /// How often idle reads wake up to notice a resize.
  static const Duration _resizePoll = Duration(milliseconds: 250);

  bool get _resized =>
      _io.terminalColumns != _columns || _io.terminalLines != _lines;

  /// What Enter, Esc and the menu's own keys do, in the order of their chips.
  /// A letter is typed into an open filter, so its chip stops naming it there.
  List<PromptKey> get _chips => <PromptKey>[
    (
      key: 'Enter',
      label: acceptLabel,
      event: const TermEvent(TermEventKind.enter),
    ),
    for (final MenuKey key in keys)
      (
        key: list.filtering && key.char != ' ' ? '' : key.key,
        label: key.label,
        event: TermEvent(TermEventKind.char, char: key.char),
      ),
    if (list.tabs.isNotEmpty)
      (key: 'Tab', label: 'Switch', event: const TermEvent(TermEventKind.tab)),
    (
      key: 'Esc',
      label: list.filtering ? 'Clear' : 'Back',
      event: const TermEvent(TermEventKind.escape),
    ),
  ];

  /// Shows the menu until an entry is chosen; backing out throws.
  MenuEntry<T> run({required bool discardPendingInput}) {
    _io.setRawMode(true);
    if (discardPendingInput) _io.drainInput();
    _io.hideCursor();
    _io.enableMouse(hover: true);
    try {
      _draw();
      while (true) {
        final int? chosen = _next();
        if (chosen != null) return list.entries[chosen];
      }
    } on TermInputUnavailable {
      throw PromptInputUnavailable(
        'stdin is not readable while waiting for "$title"',
      );
    } finally {
      _dialog == null ? _inline.clear() : _dialog.close();
      _io.disableMouse();
      _io.showCursor();
      // Leave raw mode before anything else prints: with OPOST off, "\n" does
      // not return the carriage and the next line starts mid-column.
      _io.setRawMode(false);
    }
  }

  void _draw({bool force = false}) {
    final int columns = _columns = _io.terminalColumns;
    final int lines = _lines = _io.terminalLines;
    final PromptDialog? dialog = _dialog;
    final MenuFrame frame = renderMenu<T>(
      list,
      title: title,
      badge: PromptLayer.placeBadge(MonitorTheme.cached),
      chips: _chips,
      // An inline row that reached the last column would wrap and push the
      // rest of the frame out of place.
      columns: dialog == null ? columns - 1 : columns - 4,
      lines: dialog == null ? lines : lines - 2,
      theme: MonitorTheme.cached,
      footer: footer,
      notes: dialog?.notes(columns) ?? const <String>[],
      padded: dialog != null,
      windowStart: _windowStart,
      hovered: _pointer.hovered,
      pressed: _pointer.pressed,
    );
    _window = frame.window;
    _windowStart = frame.window.start;
    int? top;
    if (dialog != null) {
      dialog.draw(frame.rows, force: force);
      if (!dialog.needsResize) top = dialog.top;
      _pointer.left = dialog.left;
    } else {
      if (force) _inline.reset();
      _inline.draw(frame.rows, MonitorTheme.cached);
      final int? first = _inline.top;
      if (first != null) top = first - 1;
    }
    _pointer
      ..top = top ?? 0
      ..areas = top == null ? <PromptArea<MenuTarget>>[] : frame.areas;
  }

  /// Handles one event and returns the entry it chose, if any.
  int? _next() {
    final TermEvent? event = _io.readEventTimeout(_resizePoll);
    if (_resized) {
      _pointer.hovered = _pointer.pressed = null;
      _pressedOutside = false;
      _draw();
    }
    if (event == null) return null;
    if (_dialog?.needsResize == true &&
        event.kind != TermEventKind.escape &&
        event.kind != TermEventKind.ctrlC) {
      return null;
    }
    final (int, String) listing = (list.tab, list.query);
    final Object look = _look;
    _updated = false;
    final int? chosen = _handle(event);
    if (chosen != null) return chosen;
    if ((list.tab, list.query) != listing) _windowStart = null;
    if (_updated || _look != look) _draw();
    return null;
  }

  /// Everything on screen that an event can change.
  Object get _look {
    final MenuTarget? hovered = _pointer.hovered;
    return (
      list.selected,
      list.tab,
      list.filtering,
      list.query,
      hovered?.part == MenuPart.entry ? null : hovered,
      _pointer.pressed?.part == MenuPart.chip ? _pointer.pressed : null,
    );
  }

  int? _handle(TermEvent event) {
    switch (event.kind) {
      case TermEventKind.mouseMove:
      case TermEventKind.mouseDown:
      case TermEventKind.mouseUp:
        return _point(event);
      case TermEventKind.wheelUp:
      case TermEventKind.wheelDown:
        list.move(event.kind == TermEventKind.wheelUp ? -1 : 1);
        return null;
      default:
        _pointer.hovered = null;
        return _press(event);
    }
  }

  int? _point(TermEvent event) {
    final MenuTarget? clicked = _pointer.follow(event);
    final MenuTarget? over = _pointer.hovered;
    if (over?.part == MenuPart.entry) list.select(over!.index);
    if (event.kind != TermEventKind.mouseMove && event.button == 0) {
      final bool outside = _dialog?.outside(event.row, event.col) ?? false;
      if (event.kind == TermEventKind.mouseUp && outside && _pressedOutside) {
        throw const PromptBackNavigation();
      }
      _pressedOutside = event.kind == TermEventKind.mouseDown && outside;
    }
    switch (clicked?.part) {
      case MenuPart.entry:
        return _offer(' ') ? null : clicked!.index;
      case MenuPart.tab:
        list.openTab(clicked!.index);
      case MenuPart.filter:
        list.openFilter();
      case MenuPart.chip:
        final TermEvent key = _chips[clicked!.index].event;
        if (key.kind != TermEventKind.char) return _press(key);
        _offer(key.char);
      case null:
        break;
    }
    return null;
  }

  int? _press(TermEvent event) {
    final int screenful = math.max(1, _window.end - _window.start - 1);
    switch (event.kind) {
      case TermEventKind.arrowUp:
        list.move(-1);
      case TermEventKind.arrowDown:
        list.move(1);
      case TermEventKind.pageUp:
        list.page(-screenful);
      case TermEventKind.pageDown:
        list.page(screenful);
      case TermEventKind.home:
        list.first();
      case TermEventKind.end:
        list.last();
      case TermEventKind.arrowLeft || TermEventKind.arrowRight
          when list.tabs.isNotEmpty && !list.filtering:
        list.stepTab(event.kind == TermEventKind.arrowLeft ? -1 : 1);
      case TermEventKind.tab when list.tabs.isNotEmpty:
        list.stepTab(event.shift ? -1 : 1);
      case TermEventKind.enter:
        return list.selected;
      case TermEventKind.escape when list.closeFilter():
        break;
      case TermEventKind.escape || TermEventKind.ctrlC:
        throw const PromptBackNavigation();
      case TermEventKind.control when event.char == 'l':
        _io.hideCursor();
        _io.enableMouse(hover: true);
        _draw(force: true);
      case TermEventKind.backspace when list.filtering:
        list.edit(event);
      case TermEventKind.char:
        return _type(event);
      default:
        break;
    }
    return null;
  }

  int? _type(TermEvent event) {
    final String char = event.char;
    if (list.filtering) {
      if (char != ' ' || !_offer(char)) list.edit(event);
      return null;
    }
    if (_offer(char)) return null;
    if (char == '/' && list.canFilter) {
      list.openFilter();
      return null;
    }
    if (list.typesToFilter) {
      if (char != ' ') {
        list
          ..openFilter()
          ..edit(event);
      }
      return null;
    }
    final int? digit = int.tryParse(char);
    if (digit != null && list.jump(digit)) return null;
    return list.shortcut(char);
  }

  /// Whether [onKey] used [key].
  bool _offer(String key) {
    final int? selected = list.selected;
    if (onKey == null) return false;
    if (selected == null) return true;
    final MenuUpdate<T>? update = onKey!(key, selected, list.choices);
    if (update == null) return false;
    list.update(update.entries);
    footer = update.footer;
    _updated = true;
    return true;
  }
}

Future<T> _menuLineFallback<T>(String title, List<MenuEntry<T>> entries) async {
  final List<int> selectable = <int>[
    for (final (int index, MenuEntry<T> entry) in entries.indexed)
      if (entry.selectable) index,
  ];
  stdout.writeln('? $title');
  for (int position = 0; position < selectable.length; position++) {
    final MenuEntry<T> entry = entries[selectable[position]];
    final String detail = entry.detail == null ? '' : '  (${entry.detail})';
    final String badge = entry.badge == null ? '' : ' [${entry.badge}]';
    stdout.writeln('  ${position + 1}) ${entry.label}$badge$detail');
  }
  stdout.write('Select [1]: ');
  String? raw;
  try {
    raw = stdin.readLineSync();
  } catch (_) {
    raw = null;
  }
  if (raw == null) {
    throw PromptInputUnavailable(
      'stdin is not readable while waiting for "$title"',
    );
  }
  final String trimmed = raw.trim().toLowerCase();
  if (trimmed == 'esc' || trimmed == 'escape' || trimmed == 'b') {
    throw const PromptBackNavigation();
  }
  for (final int index in selectable) {
    if (entries[index].shortcut?.toLowerCase() == trimmed) {
      return entries[index].value as T;
    }
  }
  final int numeric = int.tryParse(trimmed) ?? 1;
  final int position = numeric >= 1 && numeric <= selectable.length
      ? numeric - 1
      : 0;
  return entries[selectable[position]].value as T;
}
