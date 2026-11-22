/// Drops the log lines Wings replays after a reconnect that were already
/// shown before the socket dropped.
///
/// Wings answers `send logs` with the last lines of the server log, one event
/// each. Their older part is a suffix of what was shown, so replayed lines are
/// held while they still line up with some position in the shown tail. When
/// the replay stops lining up, held lines past the longest overlap that ran to
/// the end of the tail are new and are released with the line that broke it.
final class PterodactylConsoleReplayFilter {
  /// Wings replays 150 lines by default; the tail must cover that.
  static const int tailCapacity = 200;

  final List<String> _tail = <String>[];
  final List<String> _held = <String>[];

  /// Start positions in [_tail] that still match every held line.
  List<int> _candidates = const <int>[];

  /// Held lines confirmed as repeats by an overlap that reached the tail end.
  int _repeats = 0;
  bool _replaying = false;

  /// Treats the following lines as a replay of the shown tail. Call [flush]
  /// first if an earlier replay may still hold lines.
  void beginReplay() {
    _held.clear();
    _repeats = 0;
    _candidates = List<int>.generate(_tail.length, (int index) => index);
    _replaying = _tail.isNotEmpty;
  }

  /// The lines of one output event that should be shown.
  List<String> accept(List<String> lines) {
    final List<String> shown = <String>[];
    for (final String line in lines) {
      if (_replaying) {
        shown.addAll(_acceptReplayed(line));
      } else {
        shown.add(line);
        _remember(<String>[line]);
      }
    }
    return shown;
  }

  /// Ends the replay, returning held lines that never proved to be repeats.
  List<String> flush() {
    if (!_replaying) return const <String>[];
    return _finish(_held.sublist(_repeats));
  }

  List<String> _acceptReplayed(String line) {
    final int matched = _held.length;
    final List<int> continuing = <int>[
      for (final int start in _candidates)
        if (_tail[start + matched] == line) start,
    ];
    if (continuing.isEmpty) {
      return _finish(<String>[..._held.sublist(_repeats), line]);
    }
    _held.add(line);
    final int length = _held.length;
    if (continuing.any((int start) => start + length == _tail.length)) {
      _repeats = length;
    }
    _candidates = <int>[
      for (final int start in continuing)
        if (start + length < _tail.length) start,
    ];
    // Every remaining alignment ran to the end of the tail: all held lines
    // were already shown.
    if (_candidates.isEmpty) return _finish(const <String>[]);
    return const <String>[];
  }

  List<String> _finish(List<String> released) {
    _replaying = false;
    _held.clear();
    _candidates = const <int>[];
    _repeats = 0;
    _remember(released);
    return released;
  }

  void _remember(List<String> lines) {
    _tail.addAll(lines);
    final int excess = _tail.length - tailCapacity;
    if (excess > 0) _tail.removeRange(0, excess);
  }
}
