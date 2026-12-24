import 'dart:math';

import 'project_allocation.dart';
import 'project_model.dart';

const int projectEstimateSamples = 5;

/// What a target needed in its latest builds. Empty for a new target.
class ProjectNeeds {
  const ProjectNeeds({this.cores, this.memoryMiB, this.heapScale = 1});

  /// Cores that let it work as fast as it did.
  final int? cores;

  /// Memory of the whole process tree, with room to grow.
  final int? memoryMiB;
  final int heapScale;
}

/// Typical build times. Builds that skipped their tests only predict each
/// other, so [untested] picks which kind to look at.
Map<String, Duration> projectDurationEstimates(
  List<Map<String, Object?>> runs,
  Iterable<String> keys, {
  bool untested = false,
}) {
  Map<String, List<Duration>> samples = <String, List<Duration>>{};
  for (Map<String, Object?> run in runs) {
    for (Object? item in run['jobs'] as List<Object?>? ?? <Object?>[]) {
      if (item is! Map<String, Object?> ||
          item['status'] != 'succeeded' ||
          (item['untested'] == true) != untested ||
          item['reusedFrom'] != null ||
          item['startedAt'] is! String ||
          item['finishedAt'] is! String) {
        continue;
      }
      List<Duration> durations = samples.putIfAbsent(
        item['key'] as String,
        () => <Duration>[],
      );
      if (durations.length == projectEstimateSamples) continue;
      durations.add(
        DateTime.parse(
          item['finishedAt'] as String,
        ).difference(DateTime.parse(item['startedAt'] as String)),
      );
    }
  }
  Map<String, Duration> known = <String, Duration>{
    for (MapEntry<String, List<Duration>> entry in samples.entries)
      entry.key: (entry.value..sort())[entry.value.length ~/ 2],
  };
  Duration fallback = known.values.fold(
    Duration.zero,
    (Duration longest, Duration value) => value > longest ? value : longest,
  );
  return <String, Duration>{
    for (String key in keys) key: known[key] ?? fallback,
  };
}

/// Learns what each target needs from its latest builds, newest first in
/// [runs].
Map<String, ProjectNeeds> projectNeeds(
  List<Map<String, Object?>> runs, {
  bool untested = false,
}) {
  Map<String, List<Map<String, Object?>>> builds =
      <String, List<Map<String, Object?>>>{};
  for (Map<String, Object?> run in runs) {
    for (Object? item in run['jobs'] as List<Object?>? ?? <Object?>[]) {
      if (item is! Map<String, Object?> ||
          !<String>{'succeeded', 'failed'}.contains(item['status']) ||
          item['peakMemoryMiB'] is! int ||
          (item['untested'] == true) != untested) {
        continue;
      }
      List<Map<String, Object?>> samples = builds.putIfAbsent(
        item['key'] as String,
        () => <Map<String, Object?>>[],
      );
      if (samples.length < projectEstimateSamples) samples.add(item);
    }
  }
  return <String, ProjectNeeds>{
    for (MapEntry<String, List<Map<String, Object?>>> entry in builds.entries)
      entry.key: _needs(entry.value),
  };
}

ProjectNeeds _needs(List<Map<String, Object?>> samples) {
  int peak = 0;
  double cores = 0;
  for (Map<String, Object?> sample in samples) {
    peak = max(peak, sample['peakMemoryMiB'] as int);
    if (sample['typicalCores'] case num used) {
      cores = max(cores, used.toDouble());
    }
  }
  Map<String, Object?> latest = samples.first;
  Object? allocation = latest['allocation'];
  bool exhausted = latest['heapExhausted'] == true;
  int scale =
      allocation is Map<String, Object?> &&
          (exhausted ||
              latest['peakMemoryMiB'] as int > ProjectAllocation.smallMiB)
      ? allocation['heapScale'] as int? ?? 1
      : 1;
  return ProjectNeeds(
    cores: cores == 0 ? null : projectCoresFor(cores),
    memoryMiB: peak + max(peak ~/ 4, 1024),
    heapScale: exhausted ? scale * 2 : scale,
  );
}

Map<String, Duration> projectCriticalPaths(
  ProjectPlan plan,
  Map<String, Duration> estimates,
) {
  Map<String, List<String>> dependents = <String, List<String>>{};
  for (String key in plan.keys) {
    ProjectTarget target = plan.targetFor(key);
    for (String dependency in <String>{
      ...target.dependsOn,
      ...target.artifactProperties.values,
    }) {
      dependents.putIfAbsent(dependency, () => <String>[]).add(key);
    }
  }
  Map<String, Duration> paths = <String, Duration>{};
  for (String key in plan.keys.reversed) {
    Duration longest = Duration.zero;
    for (String dependent in dependents[key] ?? <String>[]) {
      if (paths[dependent]! > longest) longest = paths[dependent]!;
    }
    paths[key] = (estimates[key] ?? Duration.zero) + longest;
  }
  return paths;
}
