/// What one server's console pane shows: the chosen tab, the scroll
/// position, a search and a line selection.
library;

import 'dart:math' as math;

import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/theme.dart';
import 'console_log.dart';
import 'console_text.dart';

enum ConsoleTab {
  console('Console'),
  log('Log'),
  warnings('Warnings'),
  errors('Errors');

  const ConsoleTab(this.label);
  final String label;

  bool shows(ConsoleLine line) => switch (this) {
    console || log => true,
    warnings => line.level != ConsoleLevel.info,
    errors => line.level == ConsoleLevel.error,
  };
}

/// One screen row. A wrapped line takes several, only the first is [first].
final class ConsoleRow {
  const ConsoleRow(this.line, this.text, {required this.first});

  final ConsoleLine line;
  final String text;
  final bool first;
}

/// The rows on screen and where they sit in the whole log.
final class ConsolePage {
  const ConsolePage({
    required this.rows,
    required this.start,
    required this.end,
    required this.fresh,
    required this.following,
  });

  final List<ConsoleRow> rows;

  /// The part of the log on screen, as fractions of its length.
  final double start;
  final double end;

  /// Lines written since the view left the end.
  final int fresh;
  final bool following;

  bool get scrolls => end - start < 1;
}

final class ConsoleView {
  ConsoleView({required this.console, this.log});

  /// The raw capture of the server's terminal, or a live remote console.
  final ConsoleLog console;

  /// The server's own log file, with times and levels.
  final ConsoleLog? log;

  /// Lines loaded at most while looking back through a long log.
  static const int _lineLimit = 400000;

  List<ConsoleTab> get tabs => <ConsoleTab>[
    ConsoleTab.console,
    if (log != null) ConsoleTab.log,
    ConsoleTab.warnings,
    ConsoleTab.errors,
  ];

  ConsoleTab get tab => _tab;
  ConsoleTab _tab = ConsoleTab.console;
  set tab(ConsoleTab value) {
    if (value == _tab || !tabs.contains(value)) return;
    _tab = value;
    _rows.clear();
    _filteredFor = null;
    clearSelection();
    toEnd();
    if (query.isNotEmpty) find(query);
  }

  /// The runtime capture has no levels, so those tabs read the log file.
  ConsoleLog get source =>
      _tab == ConsoleTab.console ? console : log ?? console;

  /// How many loaded lines [tab] has and whether older ones are left out;
  /// null for the tabs that show everything.
  ({int lines, bool more})? countOf(ConsoleTab tab) {
    final ConsoleLog source = log ?? console;
    return switch (tab) {
      ConsoleTab.warnings => (
        lines: source.warnings + source.errors,
        more: !source.complete,
      ),
      ConsoleTab.errors => (lines: source.errors, more: !source.complete),
      _ => null,
    };
  }

  // --- lines ---------------------------------------------------------------

  List<int> _filtered = const <int>[];
  Object? _filteredFor;

  bool get _all => _tab == ConsoleTab.console || _tab == ConsoleTab.log;

  List<int> get _ids {
    final Object key = (source.revision, _tab);
    if (key != _filteredFor) {
      _filteredFor = key;
      _filtered = <int>[
        for (final ConsoleLine line in source.lines)
          if (_tab.shows(line)) line.id,
      ];
    }
    return _filtered;
  }

  int get _count => _all ? source.lines.length : _ids.length;

  ConsoleLine _byId(int id) => source.lines[id - source.lines.first.id];

  ConsoleLine _at(int index) => _all ? source.lines[index] : _byId(_ids[index]);

  /// The position of [id], or of the line that follows where it was.
  int _indexOf(int id) {
    if (_all) {
      return source.lines.isEmpty ? 0 : id - source.lines.first.id;
    }
    int low = 0;
    int high = _ids.length;
    while (low < high) {
      final int middle = (low + high) >> 1;
      if (_ids[middle] < id) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  // --- layout --------------------------------------------------------------

  final Map<int, List<String>> _rows = <int, List<String>>{};
  Object? _geometry;
  int _width = 80;
  int _height = 1;
  bool _wrap = true;
  MonitorTheme _theme = MonitorTheme.plain();

  List<String> _rowsOf(ConsoleLine line) {
    if (_rows.length > 4096) _rows.clear();
    return _rows[line.id] ??= _wrap
        ? wrapConsoleText(consoleLineText(line, _theme), _width)
        : <String>[
            Ansi.ellipsize(
              consoleLineText(line, _theme),
              _width,
              _theme.glyphs.ellipsis,
            ),
          ];
  }

  /// The id of the lowest line on screen; null follows new output.
  int? _anchor;

  /// Rows of the anchored line that are below the edge.
  int _hidden = 0;
  int _seen = 0;
  int _generation = -1;
  ConsolePage _page = const ConsolePage(
    rows: <ConsoleRow>[],
    start: 0,
    end: 1,
    fresh: 0,
    following: true,
  );

  bool get following => _anchor == null;

  /// Lays out the rows a pane of this size shows. Scrolling uses the size of
  /// the last layout.
  ConsolePage layout({
    required int width,
    required int height,
    required bool wrap,
    required MonitorTheme theme,
  }) {
    final Object geometry = (width, wrap, theme.depth, source);
    if (geometry != _geometry) {
      _geometry = geometry;
      _rows.clear();
    }
    _width = math.max(1, width);
    _height = math.max(1, height);
    _wrap = wrap;
    _theme = theme;
    _reconcile();
    final int count = _count;
    if (count == 0) {
      return _page = const ConsolePage(
        rows: <ConsoleRow>[],
        start: 0,
        end: 1,
        fresh: 0,
        following: true,
      );
    }
    ({List<ConsoleRow> rows, int top, int bottom}) window = _window();
    if (window.rows.length < _height && _anchor != null) {
      // The pane grew past the first line: start from the top instead.
      _fillFrom(0);
      window = _window();
    }
    final ({double start, double end}) span = _span(window.top, window.bottom);
    final int newest = source.lines.last.id;
    if (_anchor == null) _seen = newest;
    return _page = ConsolePage(
      rows: window.rows,
      start: span.start,
      end: span.end,
      fresh: _anchor == null
          ? 0
          : _all
          ? newest - _seen
          : count - _indexOf(_seen + 1),
      following: _anchor == null,
    );
  }

  /// The rows that end at the anchor, or at the last line.
  ({List<ConsoleRow> rows, int top, int bottom}) _window() {
    final int count = _count;
    final int? anchor = _anchor;
    int bottom = anchor == null ? count - 1 : _indexOf(anchor);
    if (bottom >= count) {
      toEnd();
      bottom = count - 1;
    }
    final List<ConsoleRow> rows = <ConsoleRow>[];
    int top = bottom;
    for (int index = bottom; index >= 0 && rows.length < _height; index--) {
      final ConsoleLine line = _at(index);
      final List<String> parts = _rowsOf(line);
      int last = parts.length;
      if (index == bottom) {
        _hidden = math.min(_hidden, parts.length - 1);
        last -= _hidden;
      }
      for (int part = last - 1; part >= 0 && rows.length < _height; part--) {
        rows.add(ConsoleRow(line, parts[part], first: part == 0));
      }
      top = index;
    }
    return (
      rows: rows.reversed.toList(growable: false),
      top: top,
      bottom: bottom,
    );
  }

  /// A file knows how much of it is not loaded; other tabs count lines.
  ({double start, double end}) _span(int top, int bottom) {
    final int count = _count;
    final int bytes = source.size;
    if (_all && bytes > 0) {
      return (
        start: _at(top).offset / bytes,
        end: bottom + 1 < count ? _at(bottom + 1).offset / bytes : 1,
      );
    }
    return (start: top / count, end: (bottom + 1) / count);
  }

  /// A log that started over has no line to stay at.
  void _reconcile() {
    if (_generation == source.generation) return;
    final bool first = _generation < 0;
    _generation = source.generation;
    _rows.clear();
    if (first) return;
    toEnd();
    clearSelection();
  }

  // --- scrolling -----------------------------------------------------------

  void toEnd() {
    _anchor = null;
    _hidden = 0;
  }

  void toStart() => _fillFrom(0);

  void page(int pages) => scroll(pages * math.max(1, _height - 2));

  /// Moves [rows] screen rows towards older output, or newer when negative.
  void scroll(int rows) {
    final int count = _count;
    if (count == 0 || rows == 0) return;
    final int? anchor = _anchor;
    if (anchor == null && rows < 0) return;
    int index = anchor == null
        ? count - 1
        : _indexOf(anchor).clamp(0, count - 1);
    int hidden = (anchor == null ? 0 : _hidden) + rows;
    while (hidden < 0) {
      if (index + 1 >= count) return toEnd();
      hidden += _rowsOf(_at(++index)).length;
    }
    while (true) {
      final int size = _rowsOf(_at(index)).length;
      if (hidden < size) break;
      if (index == 0) return toStart();
      hidden -= size;
      index--;
    }
    if (index == count - 1 && hidden == 0) return toEnd();
    // The first line stays at the top rather than leaving a gap above it.
    int room = _height + hidden;
    for (int above = index; room > 0; above--) {
      if (above < 0) return toStart();
      room -= _rowsOf(_at(above)).length;
    }
    _anchor = _at(index).id;
    _hidden = hidden;
  }

  /// Puts the line at [index] at the top.
  void _fillFrom(int index) {
    final int count = _count;
    int used = 0;
    for (int below = math.max(0, index); below < count; below++) {
      used += _rowsOf(_at(below)).length;
      if (used < _height) continue;
      if (below == count - 1 && used == _height) break;
      _anchor = _at(below).id;
      _hidden = used - _height;
      return;
    }
    toEnd();
  }

  /// Moves to [fraction] of the log, for a press on the scroll bar.
  void seek(double fraction) {
    final int count = _count;
    if (count == 0) return;
    if (fraction >= 1) return toEnd();
    int index = (fraction.clamp(0, 1) * count).floor();
    if (_all && source.size > 0) {
      final int offset = (fraction.clamp(0, 1) * source.size).floor();
      int low = 0;
      int high = count;
      while (low < high) {
        final int middle = (low + high) >> 1;
        if (_at(middle).offset < offset) {
          low = middle + 1;
        } else {
          high = middle;
        }
      }
      index = low;
    }
    _fillFrom(index);
  }

  /// Whether an older part of the file is about to be needed.
  bool get wantsOlder {
    if (source.complete || source.lines.length >= _lineLimit) return false;
    final int? anchor = _anchor;
    return _seeking ||
        _page.rows.length < _height ||
        anchor != null && _indexOf(anchor) < _height * 5;
  }

  // --- search --------------------------------------------------------------

  String query = '';
  int? _match;
  bool _seeking = false;
  List<int> _matches = const <int>[];
  Object? _matchedFor;

  /// Every line of this tab that contains [query], oldest first.
  List<int> get matches {
    if (query.isEmpty) return const <int>[];
    final Object key = (source.revision, _tab, query);
    if (key != _matchedFor) {
      _matchedFor = key;
      final String wanted = query.toLowerCase();
      final int count = _count;
      _matches = <int>[
        for (int index = 0; index < count; index++)
          if (_at(index).plain.toLowerCase().contains(wanted)) _at(index).id,
      ];
    }
    return _matches;
  }

  /// The line the search is at.
  int? get match => _match;

  /// 1-based position of [match], 0 without one.
  int get matchNumber {
    final int? match = _match;
    return match == null ? 0 : _lowerBound(matches, match) + 1;
  }

  /// Searches from the bottom of the screen upwards.
  void find(String text) {
    final int? from = _match ?? _anchor;
    query = text;
    _match = null;
    _seeking = false;
    final List<int> found = matches;
    if (text.isEmpty) return;
    if (found.isEmpty) {
      _seeking = !source.complete;
      return;
    }
    if (from == null) return _goTo(found.last);
    final int index = _lowerBound(found, from + 1) - 1;
    _goTo(found[math.max(0, index)]);
  }

  /// Older with a positive [step], newer with a negative one, wrapping.
  void nextMatch(int step) {
    final List<int> found = matches;
    if (found.isEmpty) return find(query);
    final int? match = _match;
    final int current = match == null
        ? found.length
        : _lowerBound(found, match);
    if (current - step < 0 && !source.complete) {
      _seeking = true;
      return;
    }
    _goTo(found[(current - step) % found.length]);
  }

  /// A search is still reading older parts of the file.
  bool get searching => _seeking;

  /// Continues a search that ran out of loaded lines.
  void resumeSearch() {
    if (!_seeking) return;
    final List<int> found = matches;
    final int? match = _match;
    if (match == null) {
      if (found.isNotEmpty) {
        _goTo(found.last);
      } else if (source.complete) {
        _seeking = false;
      }
      return;
    }
    final int index = _lowerBound(found, match);
    if (index > 0) {
      _goTo(found[index - 1]);
    } else if (source.complete) {
      _goTo(found.last);
    }
  }

  /// Shows line [id] a third of the way down.
  void _goTo(int id) {
    _seeking = false;
    _match = id;
    for (final ConsoleRow row in _page.rows) {
      if (row.line.id == id && row.first) return;
    }
    int room = _height ~/ 3;
    int index = _indexOf(id);
    while (index > 0 && room > 0) {
      room -= _rowsOf(_at(index - 1)).length;
      index--;
    }
    _fillFrom(index);
  }

  static int _lowerBound(List<int> sorted, int value) {
    int low = 0;
    int high = sorted.length;
    while (low < high) {
      final int middle = (low + high) >> 1;
      if (sorted[middle] < value) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low;
  }

  // --- selection -----------------------------------------------------------

  int? _selectionStart;
  int? _selectionEnd;

  bool get hasSelection => _selectionStart != null;

  void clearSelection() {
    _selectionStart = null;
    _selectionEnd = null;
  }

  /// Selects the line drawn on [row] of the last layout, or with [extend]
  /// everything from the first one selected to it.
  void selectRow(int row, {bool extend = false}) {
    if (_page.rows.isEmpty) return;
    final int id = _page.rows[row.clamp(0, _page.rows.length - 1)].line.id;
    if (!extend || _selectionStart == null) _selectionStart = id;
    _selectionEnd = id;
  }

  bool selected(ConsoleLine line) {
    final int? start = _selectionStart;
    final int? end = _selectionEnd;
    if (start == null || end == null) return false;
    return line.id >= math.min(start, end) && line.id <= math.max(start, end);
  }

  /// The selected lines, or the ones on screen when nothing is selected.
  List<String> copyLines() {
    if (!hasSelection) {
      return <String>[
        for (final ConsoleRow row in _page.rows)
          if (row.first || identical(row, _page.rows.first)) row.line.plain,
      ];
    }
    final int count = _count;
    return <String>[
      for (int index = 0; index < count; index++)
        if (selected(_at(index))) _at(index).plain,
    ];
  }
}

final RegExp _logHeader = RegExp(
  r'^(?:\[(?:\S+ )?(\d\d:\d\d:\d\d)[^\]]*\] ?\[[^\]]*/(\w+)\]:? ?'
  r'|\[(\d\d:\d\d:\d\d) (\w+)\]:? ?)(?:\[\] )?',
);

/// How [line] is drawn: the time and level of a log header shortened, and
/// the level's tone on text without colors of its own.
String consoleLineText(ConsoleLine line, MonitorTheme theme) {
  final RegExpMatch? header = _logHeader.firstMatch(line.text);
  String head = '';
  String body = line.text;
  if (header != null) {
    body = body.substring(header.end);
    head = '${theme.paint(header[1] ?? header[3]!, theme.faint)} ';
  }
  final String tone = switch (line.level) {
    ConsoleLevel.info => '',
    ConsoleLevel.warn => theme.warn,
    ConsoleLevel.error =>
      body.trimLeft().startsWith('at ') ? theme.muted : theme.crit,
  };
  if (header != null && line.level != ConsoleLevel.info) {
    head +=
        '${theme.paint(line.level == ConsoleLevel.warn ? 'WARN' : 'ERROR', '${theme.bold}$tone')} ';
  }
  return head + (body.contains('\x1b') ? body : theme.paint(body, tone));
}
