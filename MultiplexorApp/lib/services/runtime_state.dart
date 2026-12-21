import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// Lifecycle states for a managed server instance.
enum RuntimeState { stopped, starting, running, stopping, restarting }

/// How long a restart-pending marker is trusted before it is considered
/// stale. The generated restart script gives up after 180s, so anything
/// older than this means the relaunch never happened.
const Duration runtimeRestartMarkerTtl = Duration(seconds: 240);

/// Matches the server "ready" line ("Done (10.004s)! For help, type ...").
///
/// Requires a digit immediately after "done (" so it tolerates log formats
/// with OR without the "[time INFO]: " prefix (some console-log formats strip
/// it), while still rejecting chat like "are we done (yet)?" and intermediate
/// lines like "Done preparing level".
final RegExp _readyMarkerPattern = RegExp(r'done \(\d');

const List<String> _stopMarkers = <String>[
  'stopping server',
  'stopping the server',
  'attempting to restart',
  'shutting down the proxy',
];

/// Whether [text] contains the server ready marker. Used both for tail
/// classification and as a fallback head-scan when the marker has scrolled
/// out of the tail window on a long-running server.
bool logContainsReadyMarker(String text) =>
    _readyMarkerPattern.hasMatch(text.toLowerCase());

// Log4j still writes latest.log when its console appender cannot load.
// The runtime log is truncated at launch, but latest.log may be from a
// previous run. Only consult it if updated after this launch's error.
final _missingConsole = RegExp(
  r'^(\S+) \S+ ERROR Unable to locate appender "MinimalConsole"',
  multiLine: true,
);

RuntimeState readRuntimeLogState(File console, File latest) {
  final tail = classifyRuntimeLogTail(_readLogWindow(console, tail: true));
  if (tail != RuntimeState.starting) return tail;

  // Busy servers can push the startup marker out of the tail.
  final head = _readLogWindow(console, tail: false);
  if (logContainsReadyMarker(head)) return RuntimeState.running;
  final error = _missingConsole.firstMatch(head);
  if (error == null) return RuntimeState.starting;
  final failedAt = DateTime.tryParse(error[1]!);
  if (failedAt == null || !latest.statSync().modified.isAfter(failedAt)) {
    return RuntimeState.starting;
  }
  final state = classifyRuntimeLogTail(_readLogWindow(latest, tail: true));
  if (state != RuntimeState.starting) return state;
  return logContainsReadyMarker(_readLogWindow(latest, tail: false))
      ? RuntimeState.running
      : RuntimeState.starting;
}

String _readLogWindow(File file, {required bool tail}) {
  RandomAccessFile? reader;
  try {
    reader = file.openSync();
    final length = reader.lengthSync();
    final count = min(length, tail ? 65536 : 131072);
    if (tail) reader.setPositionSync(length - count);
    return utf8.decode(reader.readSync(count), allowMalformed: true);
  } on FileSystemException {
    return '';
  } finally {
    reader?.closeSync();
  }
}

/// Classifies the log tail of a live session into starting, running, or
/// stopping. The log file is truncated on every launch, so the most recent
/// marker in the tail reflects the current phase of this run.
RuntimeState classifyRuntimeLogTail(String logTail) {
  final String lower = logTail.toLowerCase();
  int doneIndex = -1;
  for (final RegExpMatch match in _readyMarkerPattern.allMatches(lower)) {
    doneIndex = match.start;
  }
  int stopIndex = -1;
  for (final String marker in _stopMarkers) {
    final int index = lower.lastIndexOf(marker);
    if (index > stopIndex) {
      stopIndex = index;
    }
  }

  if (stopIndex > doneIndex) {
    return RuntimeState.stopping;
  }
  if (doneIndex >= 0) {
    return RuntimeState.running;
  }
  return RuntimeState.starting;
}

/// Whether a restart-pending marker written at [modified] is still trusted
/// at [now]. Small clock skew into the future is tolerated.
bool runtimeRestartMarkerFresh(DateTime modified, DateTime now) {
  final Duration age = now.difference(modified);
  if (age.isNegative) {
    return age.abs() <= const Duration(seconds: 30);
  }
  return age <= runtimeRestartMarkerTtl;
}
