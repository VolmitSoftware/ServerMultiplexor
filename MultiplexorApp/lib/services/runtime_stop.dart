import 'dart:async';

const Duration runtimeStopTimeout = Duration(seconds: 5);

/// Local servers get a full world save before `runtime stop` forces them;
/// Iris saves alone take 9-11 seconds.
const Duration localRuntimeStopTimeout = Duration(seconds: 60);

/// `runtime stop --graceful` waits this long and never forces.
const Duration localRuntimeGracefulStopTimeout = Duration(minutes: 10);

/// When a local stop starts telling the user it is still waiting.
const Duration localRuntimeStopNotice = Duration(seconds: 5);

/// How long a server that missed the stop deadline gets to save after
/// SIGTERM before it is killed.
const Duration localRuntimeTermGrace = Duration(seconds: 15);

/// Allows one bounded graceful shutdown, then forces any remaining runtime.
/// The deadline includes requesting shutdown and checking whether it exited.
Future<bool> stopRuntime({
  required Future<void> Function() requestStop,
  required Future<bool> Function() isStopped,
  required Future<void> Function() forceStop,
  Duration timeout = runtimeStopTimeout,
  Duration pollInterval = const Duration(milliseconds: 100),
  bool allowForce = true,
}) async {
  final Stopwatch elapsed = Stopwatch()..start();
  try {
    await requestStop().timeout(timeout);
    while (elapsed.elapsed < timeout) {
      final Duration remaining = timeout - elapsed.elapsed;
      if (await isStopped().timeout(remaining)) return true;
      final Duration delay = timeout - elapsed.elapsed;
      if (delay <= Duration.zero) break;
      await Future<void>.delayed(delay < pollInterval ? delay : pollInterval);
    }
  } on TimeoutException {
    // A stalled command or health check must not postpone the force stop.
  } finally {
    elapsed.stop();
  }
  if (!allowForce) {
    throw TimeoutException(
      'Graceful shutdown did not complete; runtime was not force-stopped',
      timeout,
    );
  }
  await forceStop();
  return false;
}

/// Sends SIGTERM through [terminate], on which vanilla and Paper save the
/// world, and waits up to [grace] for [exited] before calling [kill].
/// Returns whether SIGTERM was enough.
Future<bool> terminateBeforeKill({
  required void Function() terminate,
  required Future<bool> Function() exited,
  required Future<void> Function() kill,
  Duration grace = localRuntimeTermGrace,
  Duration pollInterval = const Duration(milliseconds: 250),
}) async {
  terminate();
  final Stopwatch elapsed = Stopwatch()..start();
  while (true) {
    if (await exited()) return true;
    final Duration remaining = grace - elapsed.elapsed;
    if (remaining <= Duration.zero) break;
    await Future<void>.delayed(
      remaining < pollInterval ? remaining : pollInterval,
    );
  }
  await kill();
  return false;
}
