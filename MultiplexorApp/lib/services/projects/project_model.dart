import 'package:path/path.dart' as p;

import 'project_build_limits.dart';
import 'project_source.dart';

Map<String, Object?> projectObject(Object? value) {
  if (value is! Map<String, Object?>) {
    throw const FormatException('Expected a project object');
  }
  return value;
}

List<String> projectStrings(Object? value) {
  if (value == null) return <String>[];
  if (value is! List<Object?> || value.any((Object? item) => item is! String)) {
    throw const FormatException('Expected a list of strings');
  }
  return value.cast<String>();
}

String projectIdentifier(Object? value) {
  if (value is! String || !RegExp(r'^[a-z0-9][a-z0-9._-]*$').hasMatch(value)) {
    throw FormatException('Invalid project or target identifier: $value');
  }
  return value;
}

String projectRelativePath(Object? value) {
  if (value is! String ||
      value.isEmpty ||
      p.isAbsolute(value) ||
      p.windows.isAbsolute(value) ||
      value.contains('\\') ||
      value.contains('\u0000') ||
      value.split('/').contains('..')) {
    throw FormatException('Expected a relative project path: $value');
  }
  return value;
}

/// The numeric parts of an exact Minecraft version such as `26.1.2`.
List<int> projectMinecraftVersion(String value) =>
    _minecraftParts(value) ??
    (throw FormatException('Expected an exact Minecraft version: $value'));

List<int>? _minecraftParts(String value) {
  if (!RegExp(r'^\d+(?:\.\d+)*$').hasMatch(value)) return null;
  List<int?> parts = value.split('.').map(int.tryParse).toList();
  return parts.contains(null) ? null : parts.cast<int>();
}

int _compareMinecraft(List<int> a, List<int> b) {
  for (int index = 0; index < a.length || index < b.length; index++) {
    int comparison = (index < a.length ? a[index] : 0).compareTo(
      index < b.length ? b[index] : 0,
    );
    if (comparison != 0) return comparison;
  }
  return 0;
}

/// The bounds of a supported-version entry: an exact version or a
/// `low-high` range. Null when [value] is neither.
(List<int>, List<int>)? _minecraftSpan(String value) {
  List<String> bounds = value.split('-');
  if (bounds.length > 2) return null;
  List<int>? low = _minecraftParts(bounds.first);
  List<int>? high = _minecraftParts(bounds.last);
  if (low == null || high == null || _compareMinecraft(low, high) > 0) {
    return null;
  }
  return (low, high);
}

/// Whether [minecraft] is one of [supported], exact versions or `low-high`
/// ranges. An artifact that names no versions supports every version. An
/// unreadable version matches nothing rather than failing the caller.
bool projectMinecraftCompatible(String minecraft, List<String> supported) {
  List<int>? version = _minecraftParts(minecraft);
  if (version == null) return false;
  if (supported.isEmpty) return true;
  for (String candidate in supported) {
    (List<int>, List<int>)? span = _minecraftSpan(candidate);
    if (span != null &&
        _compareMinecraft(version, span.$1) >= 0 &&
        _compareMinecraft(version, span.$2) <= 0) {
      return true;
    }
  }
  return false;
}

/// Whether a delivery [destination] accepts [artifact]: a runtime jar for its
/// platform and Minecraft version, when it names them. A resource pack goes
/// only to a folder destination, never into a server's plugins or mods. A
/// malformed artifact record matches nothing.
bool projectArtifactMatches(
  Map<String, Object?> destination,
  Map<String, Object?> artifact,
) {
  List<String>? strings(Object? value) => value == null
      ? const <String>[]
      : value is List<Object?> && value.every((Object? item) => item is String)
      ? value.cast<String>()
      : null;
  Object? platform = destination['platform'];
  Object? minecraft = destination['minecraft'];
  Object? type = artifact['type'] ?? 'jar';
  List<String>? platforms = strings(artifact['platforms']);
  List<String>? versions = strings(artifact['minecraftVersions']);
  return artifact['role'] == 'runtime' &&
      (type == 'jar' ||
          (type == 'resourcepack' && destination['kind'] == 'directory')) &&
      platforms != null &&
      versions != null &&
      (platform is! String || platforms.contains(platform)) &&
      (minecraft is! String || projectMinecraftCompatible(minecraft, versions));
}

/// Whether [destination] narrows what it accepts; one without a platform or
/// version takes every runtime jar, so it cannot pick targets.
bool projectDestinationFilters(Map<String, Object?> destination) =>
    destination['platform'] is String || destination['minecraft'] is String;

/// The [keys] whose targets produce a jar one of the [destinations] accepts,
/// in [keys] order. Empty when any destination takes every jar, since that
/// one needs all targets built and narrowing would starve it.
List<String> projectTargetsForDestinations(
  List<Map<String, Object?>> catalog,
  Iterable<String> keys,
  List<Map<String, Object?>> destinations,
) {
  if (!destinations.every(projectDestinationFilters)) return <String>[];
  List<Map<String, Object?>> filters = destinations;
  if (filters.isEmpty) return <String>[];
  Map<String, List<Map<String, Object?>>> artifacts =
      <String, List<Map<String, Object?>>>{
        for (Map<String, Object?> project in catalog)
          for (Object? target
              in project['targets'] as List<Object?>? ?? const <Object?>[])
            if (target is Map<String, Object?>)
              '${project['id']}:${target['id']}': <Map<String, Object?>>[
                for (Object? artifact
                    in target['artifacts'] as List<Object?>? ??
                        const <Object?>[])
                  if (artifact is Map<String, Object?>) artifact,
              ],
      };
  return <String>[
    for (String key in keys)
      if ((artifacts[key] ?? const <Map<String, Object?>>[]).any(
        (Map<String, Object?> artifact) => filters.any(
          (Map<String, Object?> destination) =>
              projectArtifactMatches(destination, artifact),
        ),
      ))
        key,
  ];
}

int projectPositive(Object? value, int fallback) {
  if (value == null) return fallback;
  if (value is! int || value < 1) {
    throw FormatException('Expected a positive integer: $value');
  }
  return value;
}

class ProjectArtifact {
  ProjectArtifact.fromJson(Map<String, Object?> json)
    : path = projectRelativePath(json['path']),
      role = json['role'] as String? ?? 'runtime',
      type = json['type'] as String? ?? 'jar',
      platforms = projectStrings(json['platforms']),
      minecraftVersions = projectStrings(json['minecraftVersions']) {
    if (!<String>{'runtime', 'api', 'library'}.contains(role)) {
      throw FormatException('Unknown artifact role: $role');
    }
    if (!<String>{'jar', 'resourcepack'}.contains(type)) {
      throw FormatException('Unknown artifact type: $type');
    }
    if (type == 'resourcepack' &&
        (!path.toLowerCase().endsWith('.zip') || platforms.isNotEmpty)) {
      throw FormatException(
        'Resource pack $path must be a .zip and name no platforms',
      );
    }
    if (platforms.any(
      (String platform) => !<String>{
        'plugin',
        'fabric',
        'forge',
        'neoforge',
        'velocity',
        'bungee',
      }.contains(platform),
    )) {
      throw const FormatException('Unknown artifact platform');
    }
    for (String version in minecraftVersions) {
      if (_minecraftSpan(version) == null) {
        throw FormatException(
          'Artifact $path lists Minecraft version "$version"; use exact '
          'versions such as 26.1.2 or ranges such as 26.1-26.3',
        );
      }
    }
  }

  final String path;
  final String role;

  /// `jar`, or `resourcepack` for a pack zip.
  final String type;
  final List<String> platforms;
  final List<String> minecraftVersions;

  // Jars leave the type out so their build fingerprints stay unchanged.
  Map<String, Object?> toJson() => <String, Object?>{
    'path': path,
    'role': role,
    if (type != 'jar') 'type': type,
    'platforms': platforms,
    'minecraftVersions': minecraftVersions,
  };
}

class ProjectTarget {
  ProjectTarget.fromJson(Map<String, Object?> json)
    : id = projectIdentifier(json['id']),
      tasks = projectStrings(json['tasks']),
      arguments = projectStrings(json['arguments']),
      java = projectPositive(json['java'], 25),
      memoryMiB = projectPositive(json['memoryMiB'], projectWorkerMemoryMiB),
      workers = projectPositive(json['workers'], 1),
      dependsOn = projectStrings(json['dependsOn']),
      artifactProperties =
          (json['artifactProperties'] == null
                  ? <String, Object?>{}
                  : projectObject(json['artifactProperties']))
              .map(
                (String key, Object? value) => MapEntry(key, value as String),
              ),
      artifacts = (json['artifacts'] as List<Object?>? ?? <Object?>[])
          .map(
            (Object? value) => ProjectArtifact.fromJson(projectObject(value)),
          )
          .toList() {
    if (tasks.isEmpty || tasks.any((String task) => task.startsWith('-'))) {
      throw FormatException('Target $id needs explicit Gradle tasks');
    }
    for (String key in artifactProperties.keys) {
      if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9_.-]*$').hasMatch(key)) {
        throw FormatException('Invalid Gradle property: $key');
      }
    }
  }

  final String id;
  final List<String> tasks;
  final List<String> arguments;
  final int java;
  final int memoryMiB;
  final int workers;
  final List<String> dependsOn;
  final Map<String, String> artifactProperties;
  final List<ProjectArtifact> artifacts;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'tasks': tasks,
    'arguments': arguments,
    'java': java,
    'memoryMiB': memoryMiB,
    'workers': workers,
    'dependsOn': dependsOn,
    'artifactProperties': artifactProperties,
    'artifacts': artifacts
        .map((ProjectArtifact item) => item.toJson())
        .toList(),
  };
}

class BuildProject {
  BuildProject.fromJson(Map<String, Object?> json)
    : id = projectIdentifier(json['id']),
      name = json['name'] as String,
      sourceDependencies = projectStrings(json['sourceDependencies']),
      sourceInputs = projectStrings(json['sourceInputs']).map((String value) {
        String path = p.posix.normalize(projectRelativePath(value));
        if (path == '.') {
          throw const FormatException(
            'Source inputs must name a file or directory below the source root',
          );
        }
        return path;
      }).toList(),
      sourceRoot = json['sourceRoot'] as String,
      definitionHash = json['definitionHash'] as String? ?? '',
      relativePath = projectRelativePath(json['relativePath']),
      source = json['source'] == null
          ? null
          : ProjectSource.fromJson(projectObject(json['source'])),
      targets = (json['targets'] as List<Object?>)
          .map((Object? item) => ProjectTarget.fromJson(projectObject(item)))
          .toList() {
    if (json['schema'] != 1) {
      throw const FormatException('Invalid project schema');
    }
    if (sourceInputs.toSet().length != sourceInputs.length) {
      throw FormatException('Project $id requires unique source inputs');
    }
    if (targets.isEmpty ||
        targets.map((ProjectTarget t) => t.id).toSet().length !=
            targets.length) {
      throw FormatException('Project $id requires unique targets');
    }
  }

  final String id;
  final String name;
  final List<String> sourceDependencies;
  final List<String> sourceInputs;
  final String sourceRoot;
  final String definitionHash;
  final String relativePath;

  /// The source a run builds this project from; null in the catalog.
  final ProjectSource? source;
  final List<ProjectTarget> targets;
  String get directory => p.join(sourceRoot, relativePath);

  BuildProject withSource(ProjectSource? source) => BuildProject.fromJson(
    <String, Object?>{...toJson(), 'source': source?.toJson()},
  );
  ProjectTarget target(String id) => targets.firstWhere(
    (ProjectTarget target) => target.id == id,
    orElse: () => throw FormatException('Unknown target: ${this.id}:$id'),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 1,
    'id': id,
    'name': name,
    'sourceDependencies': sourceDependencies,
    'sourceInputs': sourceInputs,
    'sourceRoot': sourceRoot,
    'relativePath': relativePath,
    'definitionHash': definitionHash,
    'source': ?source?.toJson(),
    'targets': targets.map((ProjectTarget target) => target.toJson()).toList(),
  };
}

class ProjectPlan {
  ProjectPlan(this.projects, Iterable<String> requested) {
    for (String key in requested) {
      _visit(key, <String>{});
    }
    for (String key in keys) {
      List<String> sources = sourcesFor(key.split(':').first);
      inputsFor(key.split(':').first);
      for (int left = 0; left < sources.length; left++) {
        String first = p.normalize(projects[sources[left]]!.relativePath);
        for (int right = left + 1; right < sources.length; right++) {
          String second = p.normalize(projects[sources[right]]!.relativePath);
          if (p.equals(first, second) ||
              p.isWithin(first, second) ||
              p.isWithin(second, first)) {
            throw FormatException(
              'Source paths overlap: ${sources[left]} and ${sources[right]}',
            );
          }
        }
      }
    }
  }

  final Map<String, BuildProject> projects;
  final List<String> keys = <String>[];

  BuildProject projectFor(String key) =>
      projects[key.split(':').first] ??
      (throw FormatException('Unknown project: $key'));

  ProjectTarget targetFor(String key) {
    List<String> parts = key.split(':');
    if (parts.length != 2) {
      throw FormatException('Expected project:target: $key');
    }
    return projectFor(key).target(parts.last);
  }

  List<String> sourcesFor(String id, [Set<String>? visiting]) {
    Set<String> seen = visiting ?? <String>{};
    if (!seen.add(id)) return <String>[];
    BuildProject project =
        projects[id] ??
        (throw FormatException('Missing local source dependency: $id'));
    return <String>[
      id,
      for (String dependency in project.sourceDependencies)
        ...sourcesFor(dependency, seen),
    ];
  }

  List<ProjectSourceInput> inputsFor(String id) {
    List<BuildProject> sources = sourcesFor(
      id,
    ).map((String key) => projects[key]!).toList();
    Map<String, ProjectSourceInput> inputs = <String, ProjectSourceInput>{};
    for (BuildProject source in sources) {
      for (String path in source.sourceInputs) {
        ProjectSourceInput input = ProjectSourceInput(source.sourceRoot, path);
        for (BuildProject project in sources) {
          if (_overlaps(path, project.relativePath)) {
            throw FormatException(
              'Source input $path overlaps project ${project.id}',
            );
          }
        }
        for (ProjectSourceInput previous in inputs.values) {
          if (path == previous.relativePath && input.key == previous.key) {
            continue;
          }
          if (_overlaps(path, previous.relativePath)) {
            throw FormatException(
              'Source inputs overlap: $path and ${previous.relativePath}',
            );
          }
        }
        inputs[path] = input;
      }
    }
    return inputs.values.toList();
  }

  static bool _overlaps(String first, String second) =>
      p.equals(first, second) ||
      p.isWithin(first, second) ||
      p.isWithin(second, first);

  void _visit(String key, Set<String> visiting) {
    if (keys.contains(key)) return;
    if (!visiting.add(key)) {
      throw FormatException('Build dependency cycle at $key');
    }
    ProjectTarget target = targetFor(key);
    for (String dependency in <String>{
      ...target.dependsOn,
      ...target.artifactProperties.values,
    }) {
      _visit(dependency, visiting);
    }
    visiting.remove(key);
    keys.add(key);
  }
}

class ProjectSourceInput {
  const ProjectSourceInput(this.sourceRoot, this.relativePath);

  final String sourceRoot;
  final String relativePath;
  String get key => p.normalize(p.absolute(p.join(sourceRoot, relativePath)));
}
