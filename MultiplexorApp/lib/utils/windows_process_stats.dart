import 'dart:ffi';

import 'package:ffi/ffi.dart';

import '../services/monitor/metric_sample.dart';

const int _queryLimitedInformation = 0x1000;

/// Hundred-nanosecond steps from 1601 to 1970.
const int _unixEpoch = 116444736000000000;

/// Five minutes in the same steps.
const int _kept = 5 * 60 * 10000000;

/// `PROCESS_MEMORY_COUNTERS` for 64-bit programs.
const int _countersSize = 72;
const int _workingSetOffset = 16;

typedef _CpuReading = ({int used, int at});

/// Memory and CPU of processes on Windows, which has no `ps`.
final class WindowsProcessStats {
  WindowsProcessStats() : _kernel = DynamicLibrary.open('kernel32.dll');

  static final WindowsProcessStats instance = WindowsProcessStats();

  final DynamicLibrary _kernel;
  final Map<int, _CpuReading> _last = <int, _CpuReading>{};

  late final int Function(int, int, int) _open = _kernel
      .lookupFunction<
        IntPtr Function(Uint32, Int32, Uint32),
        int Function(int, int, int)
      >('OpenProcess');
  late final int Function(int) _close = _kernel
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  late final int Function(
    int,
    Pointer<Uint64>,
    Pointer<Uint64>,
    Pointer<Uint64>,
    Pointer<Uint64>,
  )
  _times = _kernel
      .lookupFunction<
        Int32 Function(
          IntPtr,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        ),
        int Function(
          int,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
          Pointer<Uint64>,
        )
      >('GetProcessTimes');
  late final int Function(int, Pointer<Uint8>, int) _memory = _kernel
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Uint8>, Uint32),
        int Function(int, Pointer<Uint8>, int)
      >('K32GetProcessMemoryInfo');

  Map<int, PsStat> read(List<int> pids) {
    final int limit = _now() - _kept;
    // Each platform asks for its own processes, so a missing one may live on.
    _last.removeWhere((int _, _CpuReading reading) => reading.at < limit);
    return <int, PsStat>{for (final int pid in pids) pid: ?_read(pid)};
  }

  static int _now() => DateTime.now().microsecondsSinceEpoch * 10 + _unixEpoch;

  PsStat? _read(int pid) {
    final int process = _open(_queryLimitedInformation, 0, pid);
    if (process == 0) return null;
    try {
      return using((Arena arena) {
        // FILETIME is only aligned to four bytes, which Uint64 satisfies.
        final Pointer<Uint64> times = arena<Uint64>(4);
        final Pointer<Uint8> counters = arena<Uint8>(_countersSize);
        counters.cast<Uint32>().value = _countersSize;
        if (_times(process, times, times + 1, times + 2, times + 3) == 0 ||
            _memory(process, counters, _countersSize) == 0) {
          return null;
        }
        final _CpuReading now = (used: times[2] + times[3], at: _now());
        final double cpu = cpuPercentBetween(
          _last[pid] ?? (used: 0, at: times[0]),
          now,
        );
        _last[pid] = now;
        return PsStat(
          rssBytes: (counters + _workingSetOffset).cast<Uint64>().value,
          cpuPercent: cpu,
        );
      });
    } finally {
      _close(process);
    }
  }
}

/// The share of one core used between two readings in the same time unit.
double cpuPercentBetween(
  ({int used, int at}) before,
  ({int used, int at}) after,
) {
  final int elapsed = after.at - before.at;
  final int used = after.used - before.used;
  return elapsed <= 0 || used < 0 ? 0 : used * 100 / elapsed;
}
