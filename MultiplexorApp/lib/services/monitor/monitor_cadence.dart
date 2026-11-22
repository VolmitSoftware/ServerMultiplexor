/// When the dashboard loop does work: one refresh at a time, and a frame
/// only when something on it changed.
library;

/// Runs one refresh at a time.
///
/// A cadence kick that lands while a refresh is running is dropped, so a
/// capture slower than the sweep interval is followed by a gap instead of
/// back-to-back captures. A queued kick (after an action, or a manual
/// refresh) is remembered and served once the running refresh finishes:
/// the running one may have read the state from before the action.
final class MonitorRefresher {
  MonitorRefresher(this._refresh);

  final Future<void> Function() _refresh;
  bool _running = false;
  bool _again = false;
  Future<void> _draining = Future<void>.value();

  bool get running => _running;

  void kick({bool queue = false}) {
    if (_running) {
      _again = _again || queue;
      return;
    }
    _running = true;
    _draining = _drain();
  }

  /// Completes once no refresh is running, queued reruns included, or after
  /// [limit] when one still is.
  Future<void> whenIdle(Duration limit) =>
      _draining.timeout(limit, onTimeout: () {});

  Future<void> _drain() async {
    try {
      do {
        _again = false;
        try {
          await _refresh();
        } catch (_) {
          // A failed refresh leaves the last good data on screen; the next
          // kick tries again. It must never end the session.
        }
      } while (_again);
    } finally {
      _running = false;
    }
  }
}

/// The longest a clean frame goes without being rebuilt anyway, in case a
/// change slipped past [MonitorRedrawGate.markDirty].
const Duration monitorRedrawSafetyInterval = Duration(seconds: 2);

/// Decides whether the next loop pass builds a frame.
///
/// Event-driven changes (input, a finished sweep, a new log tail, a resize,
/// a suspension) call [markDirty]. Changes driven by the clock alone (the
/// header minute, a notice expiring, the update chip) are folded into a
/// `key` the caller computes each pass; a key different from the last
/// built one rebuilds. Either way a frame is rebuilt at least every
/// [monitorRedrawSafetyInterval].
final class MonitorRedrawGate {
  bool _dirty = true;
  DateTime? _builtAt;
  Object? _builtKey;

  void markDirty() => _dirty = true;

  bool due({required DateTime now, required Object key}) {
    final DateTime? builtAt = _builtAt;
    return _dirty ||
        builtAt == null ||
        key != _builtKey ||
        now.difference(builtAt) >= monitorRedrawSafetyInterval;
  }

  void built({required DateTime now, required Object key}) {
    _dirty = false;
    _builtAt = now;
    _builtKey = key;
  }
}
