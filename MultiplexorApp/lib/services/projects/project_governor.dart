import 'dart:math';

import 'project_build_limits.dart';
import 'project_host.dart';

/// The next launch and task budgets are independent of already running JVMs.
class ProjectGovernor {
  int? _capacity;
  Duration? _healthySince;
  Duration? _pressureSince;
  int _busySamples = 0;
  int? _competingLimit;
  bool _serverSlow = false;
  int nextWorkers = 0;
  int taskSlots = 0;
  String? reason;
  double? otherCores;
  bool get constrained => reason != null;
  // Competing applications are already accounted for in nextWorkers.
  // Pressure, quiet mode and recovery must still stop extra launches.
  bool get canLend => !constrained || reason == 'other CPU load';

  void observe(ProjectHostSample host) {
    final load = host.cpuPercent;
    final build = host.buildCores;
    if (load == null || build == null) {
      otherCores = null;
      _busySamples = 0;
      return;
    }
    final other = max(0.0, host.cores * load / 100 - build);
    otherCores = other;
    // Leave one logical core for interactive work when there is competition.
    if (other >= 1) {
      if (++_busySamples >= 2) {
        _competingLimit = max(1, (host.cores - other - 1).floor());
      }
    } else {
      _busySamples = 0;
      _competingLimit = null;
    }
  }

  void decide(
    ProjectHostSample host,
    ProjectBuildLimits limits,
    Duration now, {
    double? serverTps,
  }) {
    final ceiling = min(host.cores, limits.workers);
    if (serverTps == null || serverTps >= 19.5) {
      _serverSlow = false;
    } else if (serverTps < 19) {
      _serverSlow = true;
    }
    final pressure = host.pressure || host.thermal >= 3;
    if (pressure) {
      _pressureSince ??= now;
    } else {
      _pressureSince = null;
    }
    int desired = ceiling;
    reason = null;
    if (pressure ||
        host.thermal >= 2 ||
        _serverSlow ||
        limits.mode == ProjectMode.quiet) {
      desired = 1;
      reason = host.pressure
          ? 'memory pressure'
          : host.thermal >= 2
          ? 'thermal pressure'
          : _serverSlow
          ? 'low server TPS'
          : 'quiet';
    } else if ((_competingLimit ?? ceiling) < ceiling) {
      desired = _competingLimit!;
      reason = 'other CPU load';
    }
    int capacity = _capacity ?? desired;
    if (capacity >= desired) {
      capacity = desired;
      _healthySince = null;
    } else {
      _healthySince ??= now;
      // Recover half the available headroom after a healthy sample
      // interval. Short bursts must not pin a many-core host to one worker.
      if (now - _healthySince! >= const Duration(seconds: 2)) {
        capacity += (desired - capacity + 1) ~/ 2;
        _healthySince = capacity == desired ? null : now;
      }
      if (capacity < desired) reason ??= 'recovering';
    }
    _capacity = capacity;
    nextWorkers = pressure ? 0 : capacity;
    // After a bounded pause let one task drain. A parked daemon may itself
    // own the memory that the host is waiting to reclaim.
    taskSlots = pressure && now - _pressureSince! < const Duration(seconds: 30)
        ? 0
        : capacity;
    if (limits.mode == ProjectMode.hold) {
      nextWorkers = 0;
      reason = 'new builds on hold';
    }
  }

  Map<String, Object?> get snapshot => {
    'nextWorkers': nextWorkers,
    'taskSlots': taskSlots,
    if (reason != null) 'reason': reason,
    if (otherCores != null) 'otherCores': otherCores,
  };
}
