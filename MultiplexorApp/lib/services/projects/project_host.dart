import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:ffi/ffi.dart';

import 'project_process.dart';

/// Available memory already excludes resident build processes. The allocator
/// needs only to subtract their expected remaining growth.
class ProjectHostSample {
  const ProjectHostSample(
    this.cores,
    this.totalMiB,
    this.availableMiB,
    this.pressure,
    this.cpuPercent,
    this.residentMiB, {
    this.buildCores,
    this.thermal = 0,
  });

  final int cores;
  final int totalMiB;
  final int availableMiB;
  final bool pressure;
  final double? cpuPercent;
  final double? buildCores;

  /// NSProcessInfo thermal state. 2 is serious and 3 is critical.
  final int thermal;
  final Map<int, int> residentMiB;
  int get reserveMiB => min(totalMiB ~/ 8, 2048);
}

class ProjectHostProbe {
  (int, int)? _ticks;
  final _clock = Stopwatch()..start();
  Duration? _previousTime;
  Map<int, int> _previousCpu = {};

  double? _cpu(int busy, int total) {
    final previous = _ticks;
    _ticks = (busy, total);
    if (previous == null || total <= previous.$2) return null;
    return (100 * (busy - previous.$1) / (total - previous.$2))
        .clamp(0, 100)
        .toDouble();
  }

  Future<ProjectHostSample> sample(Set<int> roots) async {
    int cores = Platform.numberOfProcessors;
    int total = 8192;
    int? available;
    bool pressure = false;
    double? cpu;
    final rows = <(int, int, int)>[];
    final cpuMillis = <int, int>{};
    if (Platform.isLinux) {
      String mem = File('/proc/meminfo').readAsStringSync();
      int? mib(String field) => int.tryParse(
        RegExp(
              '^$field:\\s+(\\d+)',
              multiLine: true,
            ).firstMatch(mem)?.group(1) ??
            '',
      )?.toInt();
      total = (mib('MemTotal') ?? (total * 1024)) ~/ 1024;
      available = (mib('MemAvailable') ?? (total * 512)) ~/ 1024;
      String? read(String path) {
        try {
          return File(path).readAsStringSync().trim();
        } on FileSystemException {
          return null;
        }
      }

      String group =
          read('/proc/self/cgroup')
              ?.split('\n')
              .where((s) => s.startsWith('0::'))
              .firstOrNull
              ?.substring(3) ??
          '/';
      // A cgroup namespace can remap this process's cgroup to the mount root.
      Directory dir = Directory('/sys/fs/cgroup$group');
      if (!dir.existsSync()) dir = Directory('/sys/fs/cgroup');
      while (dir.path.startsWith('/sys/fs/cgroup') && dir.existsSync()) {
        int? limit = int.tryParse(read('${dir.path}/memory.max') ?? '');
        int? current = int.tryParse(read('${dir.path}/memory.current') ?? '');
        if (limit != null && current != null) {
          total = min(total, limit >> 20);
          available = min(available!, max(0, limit - current) >> 20);
        }
        final quota = read('${dir.path}/cpu.max')?.split(' ');
        if (quota != null &&
            quota.length == 2 &&
            int.tryParse(quota.first) != null) {
          cores = min(
            cores,
            max(1, (int.parse(quota.first) / int.parse(quota.last)).ceil()),
          );
        }
        if (dir.path == '/sys/fs/cgroup') break;
        dir = dir.parent;
      }
      final ticks = File('/proc/stat')
          .readAsLinesSync()
          .first
          .trim()
          .split(RegExp(r'\s+'))
          .skip(1)
          .take(8)
          .map(int.parse)
          .toList();
      final sum = ticks.fold(0, (a, b) => a + b);
      cpu = _cpu(sum - ticks[3] - ticks[4], sum);
      String psi = read('/proc/pressure/memory') ?? '';
      pressure =
          (double.tryParse(
                RegExp(r'full avg10=([\d.]+)').firstMatch(psi)?.group(1) ?? '',
              ) ??
              0) >
          1;
    } else if (Platform.isMacOS) {
      final probes = await Future.wait([
        runProjectTool('sysctl', [
          '-n',
          'hw.memsize',
          'kern.memorystatus_vm_pressure_level',
        ]),
        runProjectTool('vm_stat', []),
      ]);
      final values = probes[0]?.output.trim().split('\n') ?? [];
      if (values.isNotEmpty) {
        total = (int.tryParse(values.first) ?? total << 20) >> 20;
      }
      pressure = values.length > 1 && (int.tryParse(values.last) ?? 1) > 1;
      String vm = probes[1]?.output ?? '';
      int page =
          int.tryParse(
            RegExp(r'page size of (\d+)').firstMatch(vm)?.group(1) ?? '',
          ) ??
          0;
      int pages(String name) =>
          int.tryParse(
            RegExp(
                  '^$name:\\s+(\\d+)',
                  multiLine: true,
                ).firstMatch(vm)?.group(1) ??
                '',
          ) ??
          0;
      if (page > 0) {
        available =
            ((pages('Pages free') +
                    pages('Pages inactive') +
                    pages('Pages speculative')) *
                page) >>
            20;
      }
      final ticks = calloc<Uint32>(4);
      final count = calloc<Uint32>()..value = 4;
      try {
        if (_hostStatistics(_hostPort, 3, ticks, count) == 0) {
          final busy = ticks[0] + ticks[1] + ticks[3];
          cpu = _cpu(busy, busy + ticks[2]);
        }
      } finally {
        calloc.free(ticks);
        calloc.free(count);
      }
    } else if (Platform.isWindows) {
      final probe = await runProjectTool('powershell.exe', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        r'''$os=Get-CimInstance Win32_OperatingSystem; $cpu=Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'"; [pscustomobject]@{total=$os.TotalVisibleMemorySize; free=$os.FreePhysicalMemory; cpu=$cpu.PercentProcessorTime; rows=@(Get-CimInstance Win32_Process | Select-Object ProcessId,ParentProcessId,WorkingSetSize,KernelModeTime,UserModeTime)} | ConvertTo-Json -Compress -Depth 3''',
      ]);
      if (probe?.exitCode == 0) {
        final data = jsonDecode(probe!.output) as Map;
        total = int.parse('${data['total']}') ~/ 1024;
        available = int.parse('${data['free']}') ~/ 1024;
        cpu = double.tryParse('${data['cpu']}');
        for (final r in data['rows'] as List) {
          final kernel = int.tryParse('${r['KernelModeTime']}');
          final user = int.tryParse('${r['UserModeTime']}');
          if (kernel != null && user != null) {
            cpuMillis[r['ProcessId'] as int] = (kernel + user) ~/ 10000;
          }
          rows.add((
            r['ProcessId'] as int,
            r['ParentProcessId'] as int,
            int.parse('${r['WorkingSetSize']}') ~/ 1024,
          ));
        }
      }
    }
    if (!Platform.isWindows && roots.isNotEmpty) {
      final ps = await runProjectTool('ps', ['-axo', 'pid=,ppid=,rss=,time=']);
      for (final line in (ps?.output ?? '').trim().split('\n')) {
        final cols = line.trim().split(RegExp(r'\s+'));
        if (cols.length == 4 && int.tryParse(cols[0]) != null) {
          final millis = projectCpuMillis(cols[3]);
          if (millis != null) cpuMillis[int.parse(cols[0])] = millis;
          rows.add((
            int.parse(cols[0]),
            int.parse(cols[1]),
            int.parse(cols[2]),
          ));
        }
      }
    }
    final children = <int, List<(int, int)>>{};
    for (final r in rows) {
      (children[r.$2] ??= []).add((r.$1, r.$3));
    }
    final rss = <int, int>{};
    final owned = <int>{};
    for (final root in roots) {
      int sum = rows.where((r) => r.$1 == root).firstOrNull?.$3 ?? 0;
      final queue = [root];
      final seen = {root};
      while (queue.isNotEmpty) {
        for (final child
            in children[queue.removeLast()] ?? const <(int, int)>[]) {
          if (!seen.add(child.$1)) continue;
          sum += child.$2;
          queue.add(child.$1);
        }
      }
      rss[root] = sum ~/ 1024;
      owned.addAll(seen);
    }
    final now = _clock.elapsed;
    final elapsed = _previousTime == null
        ? 0
        : (now - _previousTime!).inMilliseconds;
    final current = {
      for (final pid in owned)
        if (cpuMillis.containsKey(pid)) pid: cpuMillis[pid]!,
    };
    double? buildCores;
    if (roots.isEmpty) {
      buildCores = 0;
    } else if (elapsed > 0 && current.keys.any(_previousCpu.containsKey)) {
      int busy = 0;
      for (final entry in current.entries) {
        busy += max(0, entry.value - (_previousCpu[entry.key] ?? 0));
      }
      buildCores = (busy / elapsed).clamp(0.0, cores.toDouble());
    }
    _previousTime = now;
    _previousCpu = current;
    return ProjectHostSample(
      cores,
      max(1, total),
      available ?? total ~/ 2,
      pressure,
      cpu,
      rss,
      buildCores: buildCores,
      thermal: Platform.isMacOS ? _thermalState() : 0,
    );
  }
}

final _machHost = DynamicLibrary.process()
    .lookupFunction<Uint32 Function(), int Function()>('mach_host_self');
final _hostPort = _machHost();
final _hostStatistics = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Uint32, Int32, Pointer<Uint32>, Pointer<Uint32>),
      int Function(int, int, Pointer<Uint32>, Pointer<Uint32>)
    >('host_statistics');

/// macOS prints mm:ss.cc, Linux also supports dd-hh:mm:ss.
int? projectCpuMillis(String value) {
  final parts = RegExp(
    r'^(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+(?:\.\d+)?)$',
  ).firstMatch(value);
  if (parts == null) return null;
  final seconds =
      int.parse(parts[1] ?? '0') * 86400 +
      int.parse(parts[2] ?? '0') * 3600 +
      int.parse(parts[3]!) * 60 +
      double.parse(parts[4]!);
  return (seconds * 1000).round();
}

// NSProcessInfo is provided by Foundation, with no extra process or poller.
int Function() _macThermalReader() {
  try {
    final foundation = DynamicLibrary.open(
      '/System/Library/Frameworks/Foundation.framework/Foundation',
    );
    final lookup = foundation
        .lookupFunction<
          IntPtr Function(Pointer<Utf8>),
          int Function(Pointer<Utf8>)
        >('objc_getClass');
    final selector = foundation
        .lookupFunction<
          IntPtr Function(Pointer<Utf8>),
          int Function(Pointer<Utf8>)
        >('sel_registerName');
    final send = foundation
        .lookupFunction<
          IntPtr Function(IntPtr, IntPtr),
          int Function(int, int)
        >('objc_msgSend');
    return using((arena) {
      final type = lookup('NSProcessInfo'.toNativeUtf8(allocator: arena));
      final info = send(
        type,
        selector('processInfo'.toNativeUtf8(allocator: arena)),
      );
      final state = selector('thermalState'.toNativeUtf8(allocator: arena));
      return () => send(info, state);
    });
  } on ArgumentError {
    return () => 0;
  }
}

final _thermalState = _macThermalReader();
