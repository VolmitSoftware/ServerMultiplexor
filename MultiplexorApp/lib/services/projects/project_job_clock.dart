/// Adds up where a job's time went. Totals land in the job record as
/// `phaseSeconds` and, for the queue, by reason as `waitSeconds`.
class ProjectJobClock {
  ProjectJobClock(this._job, {Duration Function()? elapsed})
    : _elapsed = elapsed ?? _stopwatch();

  final Map<String, Object?> _job;
  final Duration Function() _elapsed;
  final Map<String, Duration> _waits = <String, Duration>{};
  final Map<String, Duration> _phases = <String, Duration>{};
  String? _reason;
  Duration _since = Duration.zero;

  static Duration Function() _stopwatch() {
    final Stopwatch watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  /// Charges the queue time from now on to [reason].
  void wait(String reason) {
    endWait();
    _reason = reason;
    _since = _elapsed();
  }

  void endWait() {
    final String? reason = _reason;
    if (reason == null) return;
    _reason = null;
    final Duration waited = _elapsed() - _since;
    _add(_waits, reason, waited);
    _add(_phases, 'queue', waited);
    _write();
  }

  /// Runs [action] as the phase [name]; a failed phase counts as well.
  Future<T> phase<T>(String name, Future<T> Function() action) async {
    final Duration started = _elapsed();
    try {
      return await action();
    } finally {
      _add(_phases, name, _elapsed() - started);
      _write();
    }
  }

  static void _add(Map<String, Duration> totals, String name, Duration spent) {
    totals.update(
      name,
      (Duration total) => total + spent,
      ifAbsent: () => spent,
    );
  }

  void _write() {
    _job['phaseSeconds'] = _seconds(_phases);
    if (_waits.isNotEmpty) _job['waitSeconds'] = _seconds(_waits);
  }

  static Map<String, Object?> _seconds(Map<String, Duration> totals) =>
      <String, Object?>{
        for (MapEntry<String, Duration> entry in totals.entries)
          entry.key: projectSeconds(entry.value),
      };
}

/// [duration] in seconds, to a tenth.
double projectSeconds(Duration duration) =>
    (duration.inMilliseconds / 100).round() / 10;
