part of 'menu.dart';

/// A section heading as it is shown: sentence case, with JVM kept right.
String menuHeading(String label) {
  if (label.isEmpty) return '';
  final String text = label.replaceAll(
    RegExp(r'\bjvm\b', caseSensitive: false),
    'JVM',
  );
  return '${text[0].toUpperCase()}${text.substring(1)}';
}

/// What an open menu shows of its entries: the tab its titled sections put in
/// front, the entries a filter leaves, and the one that is selected.
///
/// Two or more titled sections become tabs. Entries before the first title,
/// and after a plain rule that follows the last one, are listed under every
/// tab.
class MenuList<T> {
  /// [keysTaken] is true for a menu that answers typed keys itself.
  MenuList(this._entries, {int initialIndex = 0, this.keysTaken = false}) {
    final int lastTitle = _entries.lastIndexWhere(_titled);
    int section = _shared;
    for (final (int index, MenuEntry<T> entry) in _entries.indexed) {
      if (_titled(entry)) {
        section = _headings.length;
        _headings.add(menuHeading(entry.label));
      } else if (entry.isSeparator && index > lastTitle) {
        section = _shared;
      }
      _sections.add(section);
    }
    final bool known =
        initialIndex >= 0 &&
        initialIndex < _entries.length &&
        _entries[initialIndex].selectable;
    selected = known ? initialIndex : _choicesIn(_page(0)).firstOrNull;
    if (tabs.isNotEmpty && known && _sections[initialIndex] != _shared) {
      tab = _sections[initialIndex];
    }
    _refresh();
  }

  static const int _shared = -1;

  /// Longer menus can be filtered.
  static const int _filterAbove = 9;

  static bool _titled(MenuEntry<Object?> entry) =>
      entry.isSeparator && entry.label.isNotEmpty;

  final bool keysTaken;
  final List<String> _headings = <String>[];

  /// The section each entry is in, [_shared] for none.
  final List<int> _sections = <int>[];

  /// The entry each tab was left on.
  final Map<int, int> _left = <int, int>{};
  final LineEditor _query = LineEditor();

  /// What was selected before the filter was opened.
  int? _unfiltered;

  List<MenuEntry<T>> _entries;
  List<MenuEntry<T>> get entries => _entries;

  /// The heading of each tab, none for a menu without tabs.
  List<String> get tabs => _headings.length > 1 ? _headings : const <String>[];
  int tab = 0;

  bool filtering = false;
  String get query => _query.text;
  List<String> get queryCharacters => _query.characters;

  /// The entries in view, as indexes into [entries].
  List<int> listed = const <int>[];

  /// The ones of [listed] that can be selected.
  List<int> choices = const <int>[];
  int? selected;

  bool get canFilter =>
      _entries.where((MenuEntry<T> entry) => entry.selectable).length >
      _filterAbove;

  /// Whether any typed character starts the filter.
  bool get typesToFilter =>
      canFilter &&
      !keysTaken &&
      _entries.every((MenuEntry<T> entry) => entry.shortcut == null);

  /// The unfiltered listing of every tab, or of the whole menu.
  List<List<int>> get pages => <List<int>>[
    for (int page = 0; page == 0 || page < tabs.length; page++) _page(page),
  ];

  List<int> _page(int tab) => <int>[
    for (int index = 0; index < _entries.length; index++)
      if (tabs.isEmpty ||
          _sections[index] == _shared ||
          _sections[index] == tab && !_titled(_entries[index]))
        index,
  ];

  List<int> _choicesIn(List<int> indexes) => <int>[
    for (final int index in indexes)
      if (_entries[index].selectable) index,
  ];

  /// Every entry that contains each word of the query, under the heading of
  /// its section.
  List<int> _matches() {
    final List<String> words = query.toLowerCase().split(' ');
    final List<int> matches = <int>[];
    int? heading;
    for (final (int index, MenuEntry<T> entry) in _entries.indexed) {
      if (entry.isSeparator) {
        heading = _titled(entry) ? index : null;
        continue;
      }
      final String text = Ansi.strip(
        '${entry.label} ${entry.badge ?? ''} ${entry.detail ?? ''}',
      ).toLowerCase();
      if (!words.every(text.contains)) continue;
      if (heading != null) matches.add(heading);
      heading = null;
      matches.add(index);
    }
    return matches;
  }

  void _refresh() {
    listed = query.trim().isEmpty ? _page(tab) : _matches();
    choices = _choicesIn(listed);
  }

  /// Replaces the entries of a menu that keeps its rows.
  void update(List<MenuEntry<T>> entries) {
    _entries = entries;
    _refresh();
  }

  void select(int index) => selected = index;

  /// Moves [step] entries, wrapping at both ends.
  void move(int step) {
    if (choices.isEmpty) return;
    selected = choices[(choices.indexOf(selected!) + step) % choices.length];
  }

  /// Moves [rows] entries, stopping at the ends.
  void page(int rows) {
    if (choices.isEmpty) return;
    final int target = choices.indexOf(selected!) + rows;
    selected = choices[target.clamp(0, choices.length - 1)];
  }

  void first() => selected = choices.firstOrNull;

  void last() => selected = choices.lastOrNull;

  /// Selects the listed entry [number], counting from one.
  bool jump(int number) {
    if (number < 1 || number > choices.length) return false;
    selected = choices[number - 1];
    return true;
  }

  /// The entry [key] activates, on whichever tab it is.
  int? shortcut(String key) =>
      <int>[
            ...choices,
            ..._choicesIn(<int>[for (int i = 0; i < _entries.length; i++) i]),
          ]
          .where(
            (int index) =>
                _entries[index].shortcut?.toLowerCase() == key.toLowerCase(),
          )
          .firstOrNull;

  void stepTab(int step) => openTab((tab + step) % tabs.length);

  void openTab(int index) {
    closeFilter();
    final int? leaving = selected;
    if (leaving != null && _sections[leaving] == tab) _left[tab] = leaving;
    tab = index;
    _refresh();
    selected =
        _left[tab] ??
        choices.where((int entry) => _sections[entry] == tab).firstOrNull ??
        choices.firstOrNull;
  }

  void openFilter() {
    if (filtering) return;
    filtering = true;
    _unfiltered = selected;
  }

  /// Drops the filter and returns whether there was one. The entry it found
  /// stays selected.
  bool closeFilter() {
    if (!filtering) return false;
    filtering = false;
    _query.clear();
    selected ??= _unfiltered;
    final int section = selected == null ? _shared : _sections[selected!];
    if (tabs.isNotEmpty && section != _shared) tab = section;
    _refresh();
    return true;
  }

  /// Applies a typed character or a Backspace to the query.
  void edit(TermEvent event) {
    if (query.isEmpty && event.kind == TermEventKind.backspace) {
      closeFilter();
      return;
    }
    if (!_query.handle(event)) return;
    _refresh();
    if (query.trim().isEmpty) {
      selected = _unfiltered;
      return;
    }
    final String start = query.trim().toLowerCase();
    selected =
        choices
            .where(
              (int index) => Ansi.strip(
                _entries[index].label,
              ).toLowerCase().startsWith(start),
            )
            .firstOrNull ??
        choices.firstOrNull;
  }
}
