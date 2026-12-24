import 'dart:math';

import 'project_build_limits.dart';
import 'project_host.dart';

typedef _Reading = ({Duration at, double other, double idle});

/// Decides how many cores builds may use together. Readings are averaged
/// over [window], so a short burst changes nothing.
class ProjectGovernor {
  static const Duration window = Duration(seconds: 10);

  /// Slow servers hold builds back this long before builds stop being blamed.
  static const Duration serverPatience = Duration(minutes: 1);

  final List<_Reading> _readings = <_Reading>[];
  bool _serversSlow = false;
  bool _serversIgnored = false;
  Duration? _slowSince;

  /// The cores builds may use together, always at least one.
  int cores = 1;

  /// Cores nobody used, or null until a whole [window] was measured.
  double? idleCores;

  /// Cores used by programs other than builds.
  double? otherCores;

  /// Why no further build may start.
  String? reason;

  /// Whether not even a first build may start.
  bool halted = false;

  /// Whether open builds should make room, newest first.
  bool strained = false;

  void observe(
    ProjectHostSample host,
    ProjectBuildLimits limits,
    Duration now, {
    double? serverTps,
  }) {
    if (host.cpuPercent case final double percent) {
      final double busy = host.cores * percent / 100;
      _readings.add((
        at: now,
        other: max(0, busy - (host.buildCores ?? 0)),
        idle: max(0, host.cores - busy),
      ));
    }
    _readings.removeWhere((_Reading reading) => now - reading.at > window);
    otherCores = _average((_Reading reading) => reading.other);
    idleCores =
        _readings.isNotEmpty &&
            now - _readings.first.at >= window - const Duration(seconds: 2)
        ? _average((_Reading reading) => reading.idle)
        : null;
    _watchServers(serverTps, now);
    decide(host, limits);
  }

  /// Applies [limits] to the readings so far.
  void decide(ProjectHostSample host, ProjectBuildLimits limits) {
    reason = switch (limits.mode) {
      ProjectMode.hold => 'new builds on hold',
      _ when host.pressure => 'memory pressure',
      _ when host.thermal >= 2 => 'thermal pressure',
      _ when _serversSlow && !_serversIgnored => 'low server TPS',
      ProjectMode.quiet => 'quiet',
      ProjectMode.auto => null,
    };
    strained =
        host.pressure ||
        host.thermal >= 2 ||
        (_serversSlow && !_serversIgnored);
    halted =
        limits.mode == ProjectMode.hold || host.pressure || host.thermal >= 3;
    // One core stays free for whoever sits at the machine.
    cores = limits.mode == ProjectMode.quiet
        ? 1
        : max(
            1,
            min(limits.workers, (host.cores - (otherCores ?? 0) - 1).round()),
          );
  }

  double? _average(double Function(_Reading) value) => _readings.isEmpty
      ? null
      : _readings.fold(
              0.0,
              (double sum, _Reading reading) => sum + value(reading),
            ) /
            _readings.length;

  void _watchServers(double? tps, Duration now) {
    if (tps == null || tps >= 19.5) {
      _serversSlow = false;
      _serversIgnored = false;
    } else if (tps < 19) {
      _serversSlow = true;
    }
    if (!_serversSlow) {
      _slowSince = null;
      return;
    }
    _slowSince ??= now;
    if (now - _slowSince! >= serverPatience) _serversIgnored = true;
  }

  Map<String, Object?> get snapshot => <String, Object?>{
    'cores': cores,
    'reason': ?reason,
    'otherCores': ?otherCores,
    'idleCores': ?idleCores,
  };
}
