import 'dart:io';
import 'dart:math';

const int projectDefaultCacheGiB = 40;

/// Initial memory estimate per Gradle worker, including its share of test
/// and compiler processes. Larger declarations and measured peaks take priority.
const int projectWorkerMemoryMiB = 1536;

/// Workspaces are evicted until this much disk stays free, whatever the cap.
const int projectFreeSpaceFloorGiB = 20;

enum ProjectMode {
  auto,
  quiet,
  hold;

  static ProjectMode parse(Object? value) =>
      values.where((mode) => mode.name == value).firstOrNull ??
      (throw const FormatException('Build mode must be auto, quiet or hold'));
}

class ProjectBuildLimits {
  ProjectBuildLimits({
    required this.jobs,
    required this.memoryMiB,
    required this.workers,
    this.auto = false,
    this.mode = ProjectMode.auto,
    this.cacheGiB = projectDefaultCacheGiB,
  }) {
    _positive('jobs', jobs);
    _positive('memoryMiB', memoryMiB);
    _positive('workers', workers);
    _positive('cacheGiB', cacheGiB);
  }

  factory ProjectBuildLimits.defaults() => _defaults;

  factory ProjectBuildLimits.fromJson(Map<String, Object?> json) {
    if (json['schema'] != 1) {
      throw const FormatException('Invalid project build limits schema');
    }
    final mode = ProjectMode.parse(json['mode'] ?? 'auto');
    // Older versions wrote auto together with sticky numeric ceilings.
    // Always resolve automatic mode from this host, even for those files.
    if (json['auto'] == true) {
      final host = ProjectBuildLimits.defaults();
      return ProjectBuildLimits(
        auto: true,
        mode: mode,
        jobs: host.jobs,
        workers: host.workers,
        memoryMiB: host.memoryMiB,
        cacheGiB: _positive(
          'cacheGiB',
          json['cacheGiB'] ?? projectDefaultCacheGiB,
        ),
      );
    }
    return ProjectBuildLimits(
      mode: mode,
      jobs: _positive('jobs', json['jobs']),
      memoryMiB: _positive('memoryMiB', json['memoryMiB']),
      workers: _positive('workers', json['workers']),
      cacheGiB: json['cacheGiB'] == null
          ? projectDefaultCacheGiB
          : _positive('cacheGiB', json['cacheGiB']),
    );
  }

  static final ProjectBuildLimits _defaults = ProjectBuildLimits(
    auto: true,
    jobs: max(1, Platform.numberOfProcessors),
    memoryMiB: projectDefaultMemory(),
    workers: max(1, Platform.numberOfProcessors),
  );

  final bool auto;
  final ProjectMode mode;

  bool get hasCeilings => !auto;
  final int jobs;
  final int memoryMiB;
  final int workers;
  final int cacheGiB;
  String get jobsLabel => jobs == 1 ? '1 job' : '$jobs jobs';
  String get workersLabel => workers == 1 ? '1 worker' : '$workers workers';
  String get summary => <String>[
    if (mode == ProjectMode.quiet) 'Quiet',
    if (mode == ProjectMode.hold) 'On hold',
    if (auto) 'Automatic',
    if (hasCeilings) '$jobsLabel / $memoryMiB MiB / $workersLabel',
  ].join(' · ');

  /// Host capacity is a runtime observation and must never become policy.
  Map<String, Object?> toSettings() => <String, Object?>{
    'schema': 1,
    if (auto) 'auto': true,
    if (mode != ProjectMode.auto) 'mode': mode.name,
    if (!auto) ...{'jobs': jobs, 'memoryMiB': memoryMiB, 'workers': workers},
    'cacheGiB': cacheGiB,
  };

  Map<String, Object?> toJson() => {
    ...toSettings(),
    'jobs': jobs,
    'memoryMiB': memoryMiB,
    'workers': workers,
  };

  static int _positive(String name, Object? value) {
    if (value is! int || value < 1) {
      throw FormatException(
        'Project build limit $name must be a positive integer',
      );
    }
    return value;
  }
}

int projectDefaultMemory() {
  int bytes = 0;
  if (Platform.isMacOS) {
    ProcessResult result = Process.runSync('sysctl', <String>[
      '-n',
      'hw.memsize',
    ]);
    if (result.exitCode == 0) {
      bytes = int.tryParse('${result.stdout}'.trim()) ?? 0;
    }
  } else if (Platform.isWindows) {
    final result = Process.runSync('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      '(Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory',
    ]);
    if (result.exitCode == 0) {
      bytes = int.tryParse('${result.stdout}'.trim()) ?? 0;
    }
  } else if (Platform.isLinux && File('/proc/meminfo').existsSync()) {
    RegExpMatch? match = RegExp(
      r'MemTotal:\s+(\d+)',
    ).firstMatch(File('/proc/meminfo').readAsStringSync());
    bytes = match == null ? 0 : int.parse(match[1]!) * 1024;
  }
  return bytes == 0 ? 8192 : max(1, bytes ~/ (1024 * 1024));
}
