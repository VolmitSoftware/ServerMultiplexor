import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'project_build_limits.dart';
import 'project_host.dart';
import 'project_governor.dart';

class ProjectAllocation {
  ProjectAllocation(this.workers, this.memoryMiB);
  final int workers;
  final int memoryMiB;
  int get daemonHeapMiB => max(64, memoryMiB ~/ 2);
  int get testForks =>
      max(1, min(workers, memoryMiB ~/ projectWorkerMemoryMiB));
  int get forkHeapMiB => max(32, memoryMiB ~/ 4 ~/ testForks);
  int? pid;
  int peakMemoryMiB = 0;
  final waitingTasks = <String>{};

  Map<String, Object?> toJson() => {
    'workers': workers,
    'memoryMiB': memoryMiB,
    'testForks': testForks,
    'daemonHeapMiB': daemonHeapMiB,
    'forkHeapMiB': forkHeapMiB,
  };

  List<String> gradleArguments(String directory, List<String> arguments) {
    String? setting(String key) {
      final explicit = arguments
          .where((a) => a.startsWith('-D$key='))
          .lastOrNull;
      if (explicit != null) return explicit.substring(key.length + 3);
      for (final path in [
        if (Platform.environment['GRADLE_USER_HOME'] case String home)
          p.join(home, 'gradle.properties')
        else if ((Platform.environment['HOME'] ??
                Platform.environment['USERPROFILE'])
            case String home)
          p.join(home, '.gradle', 'gradle.properties'),
        p.join(directory, 'gradle.properties'),
      ]) {
        final file = File(path);
        if (!file.existsSync()) continue;
        final match = RegExp(
          '^\\s*${RegExp.escape(key)}\\s*[=:]\\s*(.*)\$',
          multiLine: true,
        ).firstMatch(file.readAsStringSync());
        if (match != null) return match[1]!.trim();
      }
      return null;
    }

    String existing = setting('org.gradle.jvmargs') ?? '-Dfile.encoding=UTF-8';
    // Preserve module opens, encodings and other toolchain requirements.
    String jvm = existing
        .replaceAll(
          RegExp(
            r'(?:^|\s)(?:-Xm[sx]\S+|-XX:ActiveProcessorCount=\d+)(?=\s|$)',
          ),
          '',
        )
        .trim();
    if (Platform.isMacOS) jvm = '$jvm -Dapple.awt.UIElement=true';
    return [
      '--max-workers=$workers',
      if (workers > 1 &&
          !arguments.contains('--parallel') &&
          !arguments.contains('--no-parallel') &&
          setting('org.gradle.parallel') != 'false')
        '--parallel',
      '-Dorg.gradle.jvmargs=$jvm -Xms${min(256, daemonHeapMiB)}m -Xmx${daemonHeapMiB}m -XX:ActiveProcessorCount=$workers',
      if (!arguments.any(
        (a) => a.startsWith('-Pkotlin.compiler.execution.strategy='),
      ))
        '-Pkotlin.compiler.execution.strategy=in-process',
    ];
  }

  Map<String, String> get environment => {
    'MULTIPLEXOR_GRADLE_WORKERS': '$workers',
    'MULTIPLEXOR_TEST_FORKS': '$testForks',
    'MULTIPLEXOR_FORK_HEAP_MIB': '$forkHeapMiB',
    'CARGO_BUILD_JOBS': '$workers',
    'CMAKE_BUILD_PARALLEL_LEVEL': '$workers',
  };
}

class _Request {
  _Request(
    this.run,
    this.key,
    this.limits,
    this.auto,
    this.memory,
    this.workers,
    this.priority,
    this.blocked,
    this.cancelled,
    this.onWait,
    this.elastic,
  );
  final String run, key;
  final ProjectBuildLimits limits;
  final bool auto;
  final bool elastic;
  final DateTime submitted = DateTime.now();
  final void Function(String)? onWait;
  final int memory, workers;
  final Duration priority;
  final bool Function() blocked, cancelled;
  final granted = Completer<ProjectAllocation>();
  String? reason;
}

class ProjectAdmission {
  ProjectAdmission(
    this.limits, {
    Future<ProjectHostSample> Function(Set<int>)? probe,
    this.freeDiskBytes,
    this.serverTps,
  }) : _sample = probe ?? ProjectHostProbe().sample;
  final ProjectBuildLimits Function() limits;
  final double? Function()? serverTps;
  final _governor = ProjectGovernor();
  final _elapsed = Stopwatch()..start();
  final Future<ProjectHostSample> Function(Set<int>) _sample;
  final Future<int?> Function()? freeDiskBytes;
  final _waiting = <_Request>[];
  final _active = <_Request, ProjectAllocation>{};
  final _served = <String, int>{};
  int _turn = 0;
  bool _scheduled = false;
  bool _dirty = false;
  Timer? _timer;
  ProjectHostSample? _host;
  DateTime? _sampledAt;
  int? _diskBytes;
  int dependencies = 0;
  int _workerCapacity = 0;
  int _idleSamples = 0;
  int _borrowable = 0;
  Map<String, Object?> get snapshot {
    final reasons = <String, int>{
      if (dependencies > 0) 'dependency': dependencies,
    };
    for (final r in _waiting) {
      final reason = r.reason;
      if (reason != null) {
        reasons.update(reason, (v) => v + 1, ifAbsent: () => 1);
      }
    }
    return {
      'running': _active.length,
      'sampledAt': _sampledAt?.millisecondsSinceEpoch,
      'ready': _waiting.length,
      'workersUsed': _active.values.fold<int>(0, (n, a) => n + a.workers),
      'workers': _workerCapacity,
      ..._governor.snapshot,
      'waitingTasks': [for (final a in _active.values) ...a.waitingTasks],
      'memoryPressure': _host?.pressure,
      'thermal': _host?.thermal,
      'buildCores': _host?.buildCores,
      'memoryAvailableMiB': _host?.availableMiB,
      'cpuPercent': _host?.cpuPercent,
      'waiting': reasons,
    };
  }

  Future<T> run<T>({
    required String run,
    required String key,
    required ProjectBuildLimits ceiling,
    required int memory,
    required int workers,
    required bool auto,
    required Future<T> Function(ProjectAllocation) build,
    Duration priority = Duration.zero,
    bool Function()? blocked,
    bool Function()? cancelled,
    void Function(String)? onWait,
    bool elastic = false,
  }) async {
    final request = _Request(
      run,
      key,
      ceiling,
      auto,
      memory,
      workers,
      priority,
      blocked ?? () => false,
      cancelled ?? () => false,
      onWait,
      elastic,
    );
    _waiting.add(request);
    wake();
    final allocation = await request.granted.future;
    try {
      return await build(allocation);
    } finally {
      _active.remove(request);
      wake();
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
          if (_active.isNotEmpty || _waiting.isNotEmpty) await _admit();
        }
      } catch (e, st) {
        for (final r in _waiting) {
          r.granted.completeError(e, st);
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

  Future<void> _admit() async {
    if (_sampledAt == null ||
        DateTime.now().difference(_sampledAt!) >= const Duration(seconds: 1)) {
      final roots = {
        for (final a in _active.values)
          if (a.pid != null) a.pid!,
      };
      _host = await _sample(roots);
      _governor.observe(_host!);
      _diskBytes = await freeDiskBytes?.call();
      _sampledAt = DateTime.now();
      // A single Gradle invocation cannot change its worker cap after launch.
      // Lend idle cores only after two low-utilization samples and only to
      // another unrestricted auto run. Never lend more than once per sample.
      final load = _host!.cpuPercent;
      _idleSamples =
          load != null &&
              _host!.buildCores != null &&
              load < 75 &&
              _active.isNotEmpty
          ? _idleSamples + 1
          : 0;
      _borrowable = _idleSamples >= 2
          ? (_host!.cores * (1 - load! / 100)).floor()
          : 0;
      for (final a in _active.values) {
        a.peakMemoryMiB = max(a.peakMemoryMiB, _host!.residentMiB[a.pid] ?? 0);
      }
    }
    final h = _host!;
    final global = limits();
    _workerCapacity = min(global.workers, h.cores);
    _governor.decide(h, global, _elapsed.elapsed, serverTps: serverTps?.call());
    final capacity = _governor.nextWorkers;
    final maximum = min(global.memoryMiB, h.totalMiB - h.reserveMiB);
    int freeMemory = h.availableMiB - h.reserveMiB;
    int reservedMemory = 0;
    int usedWorkers = 0;
    for (final a in _active.values) {
      freeMemory -= max(0, a.memoryMiB - (h.residentMiB[a.pid] ?? 0));
      usedWorkers += a.workers;
      reservedMemory += a.memoryMiB;
    }
    final remaining = [..._waiting];
    while (remaining.isNotEmpty) {
      // Round-robin between runs, retaining the dependency critical path
      // within each run. Initial ties preserve arrival order.
      var r = remaining.first;
      for (final next in remaining.skip(1)) {
        final age = (_served[next.run] ?? 0).compareTo(_served[r.run] ?? 0);
        if (age < 0 ||
            (age == 0 && next.run == r.run && next.priority > r.priority)) {
          r = next;
        }
      }
      remaining.remove(r);
      final budget = r.limits;
      if (r.cancelled() || r.memory > min(budget.memoryMiB, maximum)) {
        _waiting.remove(r);
        r.granted.completeError(
          StateError(
            r.cancelled()
                ? 'Build cancelled'
                : '${r.key} needs ${r.memory} MiB; usable budget is ${min(budget.memoryMiB, maximum)} MiB',
          ),
        );
        continue;
      }
      final sameRun = _active.entries.where((e) => e.key.run == r.run);
      final runWorkers = sameRun.fold(0, (n, e) => n + e.value.workers);
      final runMemory = sameRun.fold(0, (n, e) => n + e.value.memoryMiB);
      final fixedSlots = max(0, capacity - usedWorkers);
      final canBorrow =
          fixedSlots == 0 &&
          r.elastic &&
          !global.hasCeilings &&
          !_governor.constrained &&
          _active.keys.every((a) => a.elastic) &&
          _active.keys.any((a) => a.run != r.run) &&
          usedWorkers < _workerCapacity * 2;
      final slots = min(
        canBorrow
            ? min(_borrowable, 2 * _workerCapacity - usedWorkers)
            : fixedSlots,
        budget.workers - runWorkers,
      );
      final available = min(
        global.memoryMiB - reservedMemory,
        budget.memoryMiB - runMemory,
      );
      if (_diskBytes != null &&
          _diskBytes! < (projectFreeSpaceFloorGiB << 30) &&
          _active.isEmpty) {
        _waiting.remove(r);
        r.granted.completeError(
          StateError(
            'Build volume has ${_diskBytes! >> 20} MiB free after eviction; ${projectFreeSpaceFloorGiB << 10} MiB required',
          ),
        );
        continue;
      }
      if (capacity == 0 || (slots < 1 && _governor.constrained)) {
        r.reason = _governor.reason;
      } else if (r.blocked() || _active.keys.any((a) => a.key == r.key)) {
        r.reason = 'workspace in use';
      } else if (h.pressure || freeMemory < r.memory) {
        r.reason = 'memory pressure';
      } else if (_diskBytes != null &&
          _diskBytes! < (projectFreeSpaceFloorGiB << 30)) {
        r.reason = 'disk space';
      } else if (_active.length >= global.jobs ||
          sameRun.length >= budget.jobs ||
          slots < 1 ||
          available < r.memory) {
        final allWorkersReserved =
            global.auto &&
            budget.auto &&
            slots < 1 &&
            budget.workers >= h.cores;
        r.reason = allWorkersReserved ? 'worker capacity' : 'explicit ceiling';
      } else {
        r.reason = null;
      }
      if (r.reason case String reason) {
        r.onWait?.call(reason);
        // Stop backfilling once the fair run has waited several scheduling
        // intervals for memory. Already running targets can then drain.
        if (freeMemory < r.memory &&
            !r.blocked() &&
            _active.isNotEmpty &&
            DateTime.now().difference(r.submitted) >=
                const Duration(seconds: 10)) {
          break;
        }
        continue;
      }
      int competitors = remaining
          .where(
            (n) =>
                !n.cancelled() &&
                !n.blocked() &&
                n.key != r.key &&
                n.memory + r.memory <=
                    min(freeMemory, global.memoryMiB - reservedMemory),
          )
          .length;
      // Gradle daemons serialize portions of configuration through one
      // shared cache. Balance parallelism inside and across Gradle builds
      // instead of starting a cold daemon per available core. This scales
      // with the live grant, and a smaller queue can use the entire host.
      final parallelBuilds = r.elastic
          ? max(1, (slots / sqrt(capacity)).round())
          : slots;
      final shares = min(
        parallelBuilds,
        min(global.jobs - _active.length, 1 + competitors),
      );
      final workers = r.auto ? max(1, slots ~/ shares) : min(slots, r.workers);
      if (!r.auto && workers < min(r.workers, min(capacity, budget.workers))) {
        r.reason = 'explicit ceiling';
        continue;
      }
      if (canBorrow) {
        _borrowable = 0;
        _idleSamples = 0;
      }
      // A target's declaration is its base reservation. Grow it with the
      // assigned workers while keeping capacity for the rest of the queue.
      final shareMiB = min(available, freeMemory) ~/ shares;
      // The daemon receives half of a reservation. Give it room for the
      // target's working set even when a wide queue grants just one worker.
      final desired = max(2 * r.memory, workers * projectWorkerMemoryMiB);
      final memory = r.auto ? max(r.memory, min(shareMiB, desired)) : r.memory;
      final a = ProjectAllocation(workers, memory);
      _waiting.remove(r);
      _active[r] = a;
      _served[r.run] = ++_turn;
      usedWorkers += workers;
      reservedMemory += memory;
      freeMemory -= memory;
      r.granted.complete(a);
    }
  }
}
