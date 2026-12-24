import 'dart:async';
import 'dart:math';

import 'project_allocation.dart';
import 'project_build_limits.dart';
import 'project_governor.dart';
import 'project_host.dart';

export 'project_allocation.dart';

class _Request {
  _Request({
    required this.run,
    required this.key,
    required this.limits,
    required this.cores,
    required this.memoryMiB,
    required this.heapScale,
    required this.priority,
    required this.blocked,
    required this.cancelled,
    required this.onWait,
    required this.onPause,
    required this.submitted,
  });

  final String run, key;
  final ProjectBuildLimits limits;
  final int? cores, memoryMiB;
  final int heapScale;
  final Duration priority, submitted;
  final bool Function() blocked, cancelled;
  final void Function(String)? onWait;
  final void Function(bool)? onPause;
  final Completer<ProjectAllocation> granted = Completer<ProjectAllocation>();
  Duration? started;

  /// When other targets had to start leaving this one its memory.
  Duration? held;
  bool paused = false;
  String? reason;
}

/// Decides which build starts when, and which one has to wait at its next
/// task while the machine is crowded.
///
/// A build reserves the cores it is given, and all builds together never
/// reserve more than other programs leave free. So the queue finishes builds
/// instead of opening them.
class ProjectAdmission {
  ProjectAdmission(
    this.limits, {
    Future<ProjectHostSample> Function(Set<int>)? probe,
    this.freeDiskBytes,
    this.serverTps,
    Duration Function()? elapsed,
  }) : _sample = probe ?? ProjectHostProbe().sample,
       _elapsed = elapsed ?? _stopwatch();

  static Duration Function() _stopwatch() {
    final Stopwatch watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  /// How long a new build gets to show what it needs.
  static const Duration _settling = Duration(seconds: 30);

  /// Time between two builds pausing or resuming, so each one can be felt.
  static const Duration _step = ProjectGovernor.window;

  /// How long builds wait for others to say whether they want to start too.
  static const Duration _gathering = Duration(seconds: 5);

  /// How far idle cores may stretch the budget. Builds that only wait for
  /// downloads look idle until they all start compiling.
  static const double _stretch = 1.5;

  final ProjectBuildLimits Function() limits;
  final double? Function()? serverTps;
  final Future<int?> Function()? freeDiskBytes;
  final Duration Function() _elapsed;
  final Future<ProjectHostSample> Function(Set<int>) _sample;
  final ProjectGovernor _governor = ProjectGovernor();
  final List<_Request> _waiting = <_Request>[];
  final Map<_Request, ProjectAllocation> _active =
      <_Request, ProjectAllocation>{};
  final Map<String, int> _served = <String, int>{};
  int _turn = 0;
  int _checks = 0;
  bool _scheduled = false;
  bool _dirty = false;
  Timer? _timer;
  ProjectHostSample? _host;
  Duration? _sampledAt;
  DateTime? _sampleTime;
  Duration? _lastStart;
  Duration? _lastStep;
  int? _diskBytes;
  int dependencies = 0;

  Map<String, Object?> get snapshot {
    final Map<String, int> reasons = <String, int>{
      if (dependencies > 0) 'dependency': dependencies,
    };
    for (final _Request request in _waiting) {
      if (request.reason case final String reason) {
        reasons.update(reason, (int count) => count + 1, ifAbsent: () => 1);
      }
    }
    return <String, Object?>{
      'running': _active.length,
      'sampledAt': _sampleTime?.millisecondsSinceEpoch,
      'ready': _waiting.length,
      'coresUsed': _reservedCores,
      ..._governor.snapshot,
      if (_governor.reason == null && _paused) 'reason': 'machine busy',
      'paused': <String>[
        for (final _Request request in _active.keys)
          if (request.paused) request.key,
      ],
      'memoryPressure': _host?.pressure,
      'thermal': _host?.thermal,
      'buildCores': _host?.buildCores,
      'load': _host?.load,
      'memoryAvailableMiB': _host?.availableMiB,
      'cpuPercent': _host?.cpuPercent,
      'waiting': reasons,
    };
  }

  /// Runs [build] once the machine has room for it. [cores] and [memoryMiB]
  /// are what the same build needed before, if known. Only a build with
  /// [onPause] can be paused.
  Future<T> run<T>({
    required String run,
    required String key,
    required ProjectBuildLimits ceiling,
    required Future<T> Function(ProjectAllocation) build,
    int? cores,
    int? memoryMiB,
    int heapScale = 1,
    Duration priority = Duration.zero,
    bool Function()? blocked,
    bool Function()? cancelled,
    void Function(String)? onWait,
    void Function(bool)? onPause,
  }) async {
    final _Request request = _Request(
      run: run,
      key: key,
      limits: ceiling,
      cores: cores,
      memoryMiB: memoryMiB,
      heapScale: heapScale,
      priority: priority,
      blocked: blocked ?? () => false,
      cancelled: cancelled ?? () => false,
      onWait: onWait,
      onPause: onPause,
      submitted: _elapsed(),
    );
    _waiting.add(request);
    wake();
    final ProjectAllocation allocation = await request.granted.future;
    try {
      return await build(allocation);
    } finally {
      _active.remove(request);
      wake();
    }
  }

  /// Runs [check], which finds out whether a target needs a build at all.
  /// Builds start once every check is done, so they share the cores fairly.
  Future<bool> check(Future<bool> Function() check) async {
    _checks++;
    try {
      return await check();
    } finally {
      _checks--;
      // Whoever ran the check first gets to queue its build.
      Timer.run(wake);
    }
  }

  void wake() {
    _dirty = true;
    if (_scheduled) return;
    _scheduled = true;
    scheduleMicrotask(() async {
      try {
        while (_dirty) {
          _dirty = false;
          if (_active.isEmpty && _waiting.isEmpty) continue;
          await _measure();
          _balance();
          _admit();
        }
      } catch (error, trace) {
        for (final _Request request in _waiting) {
          request.granted.completeError(error, trace);
        }
        _waiting.clear();
      } finally {
        _scheduled = false;
        if (_waiting.isEmpty && _active.isEmpty) {
          _timer?.cancel();
          _timer = null;
        } else {
          _timer ??= Timer.periodic(const Duration(seconds: 2), (_) => wake());
        }
      }
    });
  }

  Future<void> _measure() async {
    final Duration now = _elapsed();
    if (_sampledAt == null || now - _sampledAt! >= const Duration(seconds: 1)) {
      final ProjectHostSample host = await _sample(<int>{
        for (final ProjectAllocation allocation in _active.values)
          ?allocation.pid,
      });
      _host = host;
      _diskBytes = await freeDiskBytes?.call();
      _sampledAt = now;
      _sampleTime = DateTime.now();
      for (final MapEntry<_Request, ProjectAllocation> entry
          in _active.entries) {
        final int? pid = entry.value.pid;
        if (pid == null) continue;
        entry.value.record(
          residentMiB: host.residentMiB[pid] ?? 0,
          cores: entry.key.paused ? null : host.treeCores[pid],
        );
      }
      _governor.observe(host, limits(), now, serverTps: serverTps?.call());
    } else {
      // The mode may have changed since the last sample.
      _governor.decide(_host!, limits());
    }
  }

  /// The cores [request] should get at least. A build that never ran before
  /// gets the root of the machine, which balances cores per build against
  /// builds at once. Manual limits say how many builds share them.
  int _width(_Request request) {
    final ProjectBuildLimits global = limits();
    if (global.mode == ProjectMode.quiet) return 1;
    int usual = sqrt(_host!.cores).ceil();
    for (final ProjectBuildLimits manual in <ProjectBuildLimits>[
      request.limits,
      global,
    ]) {
      if (!manual.hasCeilings) continue;
      usual = min(usual, max(2, manual.workers ~/ manual.jobs));
    }
    final int most = max(
      1,
      min(_host!.cores - 1, min(request.limits.workers, global.workers)),
    );
    return min(most, request.cores ?? usual);
  }

  /// The cores [request] keeps from others. A new target keeps all it was
  /// given until it had time to show what it uses.
  int _reserved(_Request request, ProjectAllocation allocation) {
    final double? used = allocation.recentCores(_settling.inSeconds ~/ 2);
    final int expected = min(allocation.workers, _width(request));
    if (used == null || _elapsed() - request.started! < _settling) {
      return request.cores == null ? allocation.workers : expected;
    }
    return min(allocation.workers, max(expected, projectCoresFor(used)));
  }

  int get _reservedCores => _active.entries.fold(
    0,
    (int sum, MapEntry<_Request, ProjectAllocation> entry) =>
        sum + _reserved(entry.key, entry.value),
  );

  bool get _paused => _active.keys.any((_Request request) => request.paused);

  /// Pauses the newest builds while the machine is crowded and resumes the
  /// oldest paused one when it has room again. The oldest build never waits.
  void _balance() {
    final Duration now = _elapsed();
    final List<_Request> order = <_Request>[
      for (final _Request request in _active.keys)
        if (request.onPause != null) request,
    ];
    if (order.isEmpty) return;
    _setPaused(order.first, false);
    if (limits().mode == ProjectMode.quiet) {
      for (final _Request request in order.skip(1)) {
        _setPaused(request, true);
      }
      return;
    }
    if (_lastStep != null && now - _lastStep! < _step) return;
    final ProjectHostSample host = _host!;
    final double? idle = _governor.idleCores;
    final List<_Request> working = order
        .where((_Request request) => !request.paused)
        .toList();
    final int granted = working.fold(
      0,
      (int sum, _Request request) => sum + _active[request]!.workers,
    );
    final bool crowded =
        granted > _governor.cores &&
        idle != null &&
        idle < 0.5 &&
        (host.load == null || host.load! > host.cores * 1.25);
    if (_governor.strained || crowded) {
      if (working.length < 2) return;
      _setPaused(working.last, true);
      _lastStep = now;
      return;
    }
    final _Request? next = order
        .where((_Request request) => request.paused)
        .firstOrNull;
    if (next == null) return;
    if (granted + _active[next]!.workers <= _governor.cores ||
        (idle ?? 0) >= _width(next) + 1) {
      _setPaused(next, false);
      _lastStep = now;
    }
  }

  void _setPaused(_Request request, bool paused) {
    if (request.paused == paused) return;
    request.paused = paused;
    request.onPause?.call(paused);
  }

  void _admit() {
    final ProjectHostSample host = _host!;
    final ProjectBuildLimits global = limits();
    final Duration now = _elapsed();
    if (_checks > 0 &&
        _waiting.every(
          (_Request request) => now - request.submitted < _gathering,
        )) {
      return;
    }
    final int usableMiB = min(
      global.memoryMiB,
      host.totalMiB - host.reserveMiB,
    );
    int needMiB(_Request request) {
      int usual = max(4096, _width(request) * projectWorkerMemoryMiB);
      for (final ProjectBuildLimits manual in <ProjectBuildLimits>[
        request.limits,
        global,
      ]) {
        if (manual.hasCeilings) {
          usual = min(usual, manual.memoryMiB ~/ manual.jobs);
        }
      }
      return min(
        min(usableMiB, request.limits.memoryMiB),
        max(1, request.memoryMiB ?? usual),
      );
    }

    int freeMemory = host.availableMiB - host.reserveMiB;
    int drainedMemory = freeMemory;
    int reservedMemory = 0;
    for (final ProjectAllocation allocation in _active.values) {
      final int resident = host.residentMiB[allocation.pid] ?? 0;
      freeMemory -= max(0, allocation.reservedMiB - resident);
      drainedMemory += resident;
      reservedMemory += allocation.reservedMiB;
    }
    _Request? held = _heldRequest(freeMemory, needMiB);
    // Targets started since then still run once the older ones have drained,
    // so they may only use what the held target leaves over.
    int spareMemory = drainedMemory;
    if (held != null) {
      spareMemory -= needMiB(held);
      for (final MapEntry<_Request, ProjectAllocation> entry
          in _active.entries) {
        if (entry.key.started! >= held.held!) {
          spareMemory -= entry.value.reservedMiB;
        }
      }
    }
    int usedCores = _reservedCores;
    final List<_Request> remaining = <_Request>[..._waiting];
    while (remaining.isNotEmpty) {
      final _Request request = _next(remaining, held);
      remaining.remove(request);
      if (request.cancelled()) {
        _waiting.remove(request);
        request.granted.completeError(StateError('Build cancelled'));
        continue;
      }
      final bool diskFull =
          _diskBytes != null && _diskBytes! < (projectFreeSpaceFloorGiB << 30);
      if (diskFull && _active.isEmpty) {
        _waiting.remove(request);
        request.granted.completeError(
          StateError(
            'Build volume has ${_diskBytes! >> 20} MiB free after eviction; ${projectFreeSpaceFloorGiB << 10} MiB required',
          ),
        );
        continue;
      }
      final ProjectBuildLimits budget = request.limits;
      final bool manual = budget.hasCeilings || global.hasCeilings;
      final Iterable<ProjectAllocation> sameRun = _active.entries
          .where((entry) => entry.key.run == request.run)
          .map((entry) => entry.value);
      final int runCores = sameRun.fold(0, (n, a) => n + a.workers);
      final int runMemory = sameRun.fold(0, (n, a) => n + a.reservedMiB);
      final int grantedCores = _active.values.fold(0, (n, a) => n + a.workers);
      final int width = _width(request);
      final int need = needMiB(request);
      final int memoryLeft = held == null || request == held
          ? freeMemory
          : min(freeMemory, spareMemory);
      // Manual limits are hard. Otherwise the memory and cores of the
      // machine decide.
      final int limitMemory = manual
          ? min(global.memoryMiB - reservedMemory, budget.memoryMiB - runMemory)
          : usableMiB;
      final int limitCores = manual
          ? min(global.workers - grantedCores, budget.workers - runCores)
          : host.cores;
      final int freeCores = min(limitCores, _governor.cores - usedCores);
      final bool alone = _active.isEmpty;
      String? reason;
      if (_governor.halted) {
        reason = _governor.reason;
      } else if (request.blocked() ||
          _active.keys.any((_Request active) => active.key == request.key)) {
        reason = 'workspace in use';
      } else if (alone) {
        // Something always runs, even on a machine that is short of
        // everything.
      } else if (_governor.reason != null) {
        reason = _governor.reason;
      } else if (diskFull) {
        reason = 'disk space';
      } else if (manual &&
          (_active.length >= global.jobs ||
              sameRun.length >= budget.jobs ||
              limitCores < width ||
              limitMemory < need)) {
        reason = 'manual limit';
      } else if (_paused) {
        reason = 'machine busy';
      } else if (memoryLeft < need) {
        reason = 'waiting for memory';
      } else if (freeCores < width &&
          (manual || !_hasIdleCores(host, usedCores, width, now))) {
        reason = host.cores - 1 - usedCores >= width
            ? 'waiting for other programs'
            : 'waiting for cores';
      }
      request.reason = reason;
      if (reason != null) {
        request.onWait?.call(reason);
        continue;
      }
      // Cores that no other waiting build could use go to the starting ones.
      int starting = 1;
      int leftover = max(
        0,
        min(limitCores, _governor.cores - grantedCores) - width,
      );
      for (final _Request other in remaining) {
        if (_width(other) > leftover) break;
        leftover -= _width(other);
        starting++;
      }
      final int workers = manual && request.cores != null
          ? width
          : width + leftover ~/ starting;
      final int availableMiB = max(need, min(limitMemory, memoryLeft));
      final int memoryMiB = max(
        need,
        manual
            ? min(
                availableMiB ~/ starting,
                max(2 * need, workers * projectWorkerMemoryMiB),
              )
            : availableMiB ~/ starting,
      );
      final ProjectAllocation allocation = ProjectAllocation(
        workers,
        memoryMiB,
        reservedMiB: manual ? memoryMiB : need,
        heapScale: request.heapScale,
      );
      _waiting.remove(request);
      request.started = now;
      _lastStart = now;
      _active[request] = allocation;
      _served[request.run] = ++_turn;
      usedCores += workers;
      reservedMemory += allocation.reservedMiB;
      freeMemory -= allocation.reservedMiB;
      if (request == held) {
        held = null;
      } else {
        spareMemory -= allocation.reservedMiB;
      }
      request.granted.complete(allocation);
    }
  }

  /// Round-robin between runs, the critical path first within each run.
  /// Ties keep their arrival order.
  _Request _next(List<_Request> remaining, _Request? held) {
    if (held != null && remaining.contains(held)) return held;
    _Request first = remaining.first;
    for (final _Request next in remaining) {
      final int age = (_served[next.run] ?? 0).compareTo(
        _served[first.run] ?? 0,
      );
      if (age < 0 ||
          (age == 0 &&
              next.run == first.run &&
              next.priority > first.priority)) {
        first = next;
      }
    }
    return first;
  }

  /// Whether measured idle cores allow one build beyond the budget. The run
  /// queue has to agree, because a machine that swaps or waits for disks also
  /// shows idle cores.
  bool _hasIdleCores(
    ProjectHostSample host,
    int usedCores,
    int width,
    Duration now,
  ) =>
      now - _lastStart! >= _settling &&
      (_governor.idleCores ?? 0) >= width + 1 &&
      (host.load == null || host.load! <= host.cores) &&
      usedCores + width <= _governor.cores * _stretch;

  /// The target that has waited longest for memory. Without it, a steady
  /// queue of small targets could keep a large one waiting forever.
  _Request? _heldRequest(int freeMemory, int Function(_Request) needMiB) {
    if (_active.isEmpty) return null;
    final Duration now = _elapsed();
    for (final _Request request in _waiting) {
      if (request.cancelled() ||
          request.blocked() ||
          _active.keys.any((_Request active) => active.key == request.key)) {
        continue;
      }
      if (request.held == null) {
        if (freeMemory >= needMiB(request) ||
            now - request.submitted < const Duration(seconds: 10)) {
          continue;
        }
        request.held = now;
      }
      return request;
    }
    return null;
  }
}
