import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import 'project_build_limits.dart';

/// What one build may use. Projects have no say in it.
class ProjectAllocation {
  ProjectAllocation(
    this.workers,
    this.memoryMiB, {
    int? reservedMiB,
    this.heapScale = 1,
  }) {
    this.reservedMiB = reservedMiB ?? memoryMiB;
  }

  /// Heap ceilings before a build ever ran out of memory. A JVM only grows
  /// into them when it needs to.
  static const int _daemonHeapMiB = 6144;
  static const int _forkHeapMiB = 4096;

  /// A build whose processes stay below this never needs larger heaps.
  static const int smallMiB = _forkHeapMiB;

  final int workers;

  /// The most its JVMs may grow to together. [reservedMiB] is what other
  /// builds cannot use.
  final int memoryMiB;
  late final int reservedMiB;

  /// Doubles each time the build runs out of memory.
  int heapScale;
  int? pid;
  int peakMemoryMiB = 0;
  final List<double> _cores = <double>[];

  int get daemonHeapMiB =>
      max(64, min(_daemonHeapMiB * heapScale, memoryMiB ~/ 2));
  int get _forkPoolMiB =>
      max(memoryMiB ~/ 4, memoryMiB * 7 ~/ 8 - daemonHeapMiB);
  int get testForks {
    final int each = heapScale == 1
        ? projectWorkerMemoryMiB ~/ 2
        : _forkHeapMiB * heapScale;
    return max(1, min(workers, _forkPoolMiB ~/ each));
  }

  int get forkHeapMiB =>
      max(32, min(_forkHeapMiB * heapScale, _forkPoolMiB ~/ testForks));
  int get heapMiB => daemonHeapMiB + testForks * forkHeapMiB;

  /// Doubles the heaps, or returns false when there is no memory left to
  /// give.
  bool grow() {
    final int daemon = daemonHeapMiB;
    final int fork = forkHeapMiB;
    heapScale *= 2;
    if (daemonHeapMiB > daemon || forkHeapMiB > fork) return true;
    heapScale ~/= 2;
    return false;
  }

  void record({required int residentMiB, double? cores}) {
    peakMemoryMiB = max(peakMemoryMiB, residentMiB);
    if (cores != null) _cores.add(cores);
  }

  /// The cores the build stayed below four fifths of the time.
  double? get typicalCores => _typical(_cores);

  /// The same over its last [samples] readings.
  double? recentCores(int samples) =>
      _typical(_cores.sublist(max(0, _cores.length - samples)));

  static double? _typical(List<double> values) {
    if (values.isEmpty) return null;
    final List<double> sorted = <double>[...values]..sort();
    return sorted[((sorted.length - 1) * 0.8).floor()];
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'workers': workers,
    'reservedMiB': reservedMiB,
    'testForks': testForks,
    'daemonHeapMiB': daemonHeapMiB,
    'forkHeapMiB': forkHeapMiB,
    'heapScale': heapScale,
  };

  /// The Gradle settings of this build. [projectJvm] holds the JVM arguments
  /// of the project, which keep their module opens, encodings and other
  /// toolchain needs.
  List<String> gradleArguments({String projectJvm = ''}) {
    final String jvm = <String>[
      ...projectJvm
          .split(RegExp(r'\s+'))
          .where((String part) => part.isNotEmpty && !part.startsWith('-X')),
      if (!projectJvm.contains('-Dfile.encoding=')) '-Dfile.encoding=UTF-8',
      if (Platform.isMacOS) '-Dapple.awt.UIElement=true',
      '-Xms${min(256, daemonHeapMiB)}m',
      '-Xmx${daemonHeapMiB}m',
      '-XX:MaxMetaspaceSize=${max(1024, daemonHeapMiB ~/ 2)}m',
      '-XX:ActiveProcessorCount=$workers',
    ].join(' ');
    return <String>[
      '--max-workers=$workers',
      workers > 1 ? '--parallel' : '--no-parallel',
      '-Dorg.gradle.jvmargs=$jvm',
      // Builds that start Gradle themselves read the property.
      '-Porg.gradle.jvmargs=$jvm',
      '-Pkotlin.compiler.execution.strategy=in-process',
    ];
  }

  Map<String, String> get environment => <String, String>{
    'MULTIPLEXOR_TEST_FORKS': '$testForks',
    'MULTIPLEXOR_FORK_HEAP_MIB': '$forkHeapMiB',
    'CARGO_BUILD_JOBS': '$workers',
    'CMAKE_BUILD_PARALLEL_LEVEL': '$workers',
  };
}

/// The cores to give a build that typically uses [used] of them. The margin
/// lets it show that it could use more.
int projectCoresFor(double used) => max(2, (used * 1.25).ceil());

final RegExp _resourceArgument = RegExp(
  r'^(?:--max-workers=|--parallel$|--no-parallel$|--priority=|'
  r'-[DP]org\.gradle\.(?:jvmargs|workers\.max|parallel|priority)=|'
  r'-Pkotlin\.(?:compiler\.execution\.strategy|daemon\.jvmargs)=)',
);

/// The arguments of a target without those that size its build.
List<String> projectTargetArguments(List<String> arguments) {
  final List<String> kept = <String>[];
  for (int index = 0; index < arguments.length; index++) {
    final String argument = arguments[index];
    if (argument == '--max-workers' || argument == '--priority') {
      index++;
    } else if (!_resourceArgument.hasMatch(argument)) {
      kept.add(argument);
    }
  }
  return kept;
}

/// The `org.gradle.jvmargs` that Gradle would use for [directory].
String projectJvmArguments(String directory) {
  final String? home =
      Platform.environment['GRADLE_USER_HOME'] ??
      switch (Platform.environment['HOME'] ??
          Platform.environment['USERPROFILE']) {
        final String user => p.join(user, '.gradle'),
        null => null,
      };
  for (final String path in <String>[?home, directory]) {
    final File file = File(p.join(path, 'gradle.properties'));
    if (!file.existsSync()) continue;
    final RegExpMatch? match = RegExp(
      r'^\s*org\.gradle\.jvmargs\s*[=:]\s*(.*)$',
      multiLine: true,
    ).firstMatch(file.readAsStringSync());
    if (match != null) return match[1]!.trim();
  }
  return '';
}
