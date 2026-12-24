import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'project_model.dart';

const Set<String> projectExcludedDirectories = <String>{
  '.git',
  '.gradle',
  '.codegraph',
  '.idea',
  '.worktrees',
  '.build-work',
  '.buildlogs',
  '.dart_tool',
  '.manager-state',
  '.multiplexor',
  'build',
  'node_modules',
  '__pycache__',
  'target',
  '.qa',
  '.local-notes',
};

bool projectSourceEntry(String name) =>
    !projectExcludedDirectories.contains(name) &&
    !<String>{'.DS_Store', 'AGENTS.md', 'CLAUDE.md'}.contains(name) &&
    !name.startsWith('.env') &&
    !name.endsWith('.hprof') &&
    !name.endsWith('.log');

Future<String> projectFileHash(File file) async =>
    (await sha256.bind(file.openRead()).first).toString();

void moveProjectFile(File source, String target) {
  try {
    source.renameSync(target);
  } on FileSystemException catch (error) {
    if (error.osError?.errorCode != (Platform.isWindows ? 17 : 18)) rethrow;
    if (FileSystemEntity.typeSync(target, followLinks: false) !=
        FileSystemEntityType.notFound) {
      rethrow;
    }
    File temporary = File(
      '$target.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
    )..createSync(exclusive: true);
    bool installed = false;
    try {
      source.copySync(temporary.path);
      RandomAccessFile copied = temporary.openSync(mode: FileMode.append);
      try {
        copied.flushSync();
      } finally {
        copied.closeSync();
      }
      if (FileSystemEntity.typeSync(target, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw FileSystemException('Move target appeared while copying', target);
      }
      temporary.renameSync(target);
      installed = true;
      source.deleteSync();
    } on FileSystemException {
      if (installed) File(target).deleteSync();
      rethrow;
    } finally {
      if (temporary.existsSync()) temporary.deleteSync();
    }
  }
}

String projectDigest(Object? value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

void projectAtomicJson(File file, Object? value) {
  file.parent.createSync(recursive: true);
  File temporary = File('${file.path}.$pid.tmp');
  temporary.writeAsStringSync(
    '${const JsonEncoder.withIndent('  ').convert(value)}\n',
    flush: true,
  );
  temporary.renameSync(file.path);
}

Map<String, Object?> projectReadJson(File file) =>
    projectObject(jsonDecode(file.readAsStringSync()));

class ProjectSourceFile {
  const ProjectSourceFile({
    required this.path,
    required this.size,
    required this.modified,
    required this.executable,
    required this.sha256,
  });

  /// Resolved file to read; links inside the boundary are followed.
  final String path;
  final int size;
  final int modified;
  final bool executable;
  final String sha256;

  String get stamp => '${executable ? 1 : 0}:$sha256';
}

/// A captured listing of a source tree. Files and directories keep traversal
/// order so the digests stay stable.
class ProjectSourceTree {
  ProjectSourceTree._(
    this.root,
    this.files,
    this.directories, {
    required this.filtered,
  });

  final String root;
  final Map<String, ProjectSourceFile> files;
  final Set<String> directories;
  final bool filtered;

  late final String hash = projectDigest(<String, String>{
    if (!filtered)
      for (String directory in directories) '$directory/': 'directory',
    for (MapEntry<String, ProjectSourceFile> entry in files.entries)
      entry.key: entry.value.stamp,
  });

  /// The files that can change what the project declares.
  late final Map<String, ProjectSourceFile> definitions = _definitions();

  late final String definitionHash = projectDigest(<String, String>{
    for (MapEntry<String, ProjectSourceFile> entry in definitions.entries)
      entry.key: entry.value.sha256,
  });

  Map<String, ProjectSourceFile> _definitions() {
    Set<String> named = _namedDataFiles(<File>[
      for (MapEntry<String, ProjectSourceFile> entry in files.entries)
        if (projectGradleScript(entry.key)) File(entry.value.path),
    ]);
    return <String, ProjectSourceFile>{
      for (MapEntry<String, ProjectSourceFile> entry in files.entries)
        if (projectDefinitionFile(entry.key, named: named))
          entry.key: entry.value,
    };
  }
}

/// Lists and hashes [source] without copying it. Hashes in [cache] are reused
/// while a file's size, timestamp and mode match.
Future<ProjectSourceTree> indexProjectSources(
  String source, {
  String? boundary,
  bool filterSources = true,
  File? cache,
}) async {
  String allowed = Directory(boundary ?? source).resolveSymbolicLinksSync();
  String originRoot = File(source).resolveSymbolicLinksSync();
  if (originRoot != allowed && !p.isWithin(allowed, originRoot)) {
    throw FileSystemException(
      'Source input leaves the registered source root',
      source,
    );
  }
  Set<String> ignored = filterSources
      ? await _ignoredSourcePaths(Directory(originRoot))
      : <String>{};
  Map<String, Object?> previous = _readIndexCache(cache);
  Map<String, Object?> recorded = <String, Object?>{};
  bool changed = false;
  Map<String, ProjectSourceFile> files = <String, ProjectSourceFile>{};
  Set<String> directories = <String>{};
  int visited = 0;
  Future<void> visit(
    String origin,
    String relative,
    Set<String> ancestors,
  ) async {
    if (++visited % 128 == 0) await Future<void>.delayed(Duration.zero);
    if (ignored.contains(p.normalize(p.absolute(origin)))) return;
    FileSystemEntityType type = FileSystemEntity.typeSync(
      origin,
      followLinks: false,
    );
    String resolved = type == FileSystemEntityType.link
        ? Link(origin).resolveSymbolicLinksSync()
        : origin;
    if (resolved != allowed && !p.isWithin(allowed, resolved)) {
      throw FileSystemException(
        'Source link leaves the registered source root',
        origin,
      );
    }
    FileStat before = FileStat.statSync(resolved);
    if (before.type == FileSystemEntityType.directory) {
      if (ancestors.contains(resolved)) {
        throw FileSystemException('Cyclic source directory', origin);
      }
      directories.add(relative);
      List<FileSystemEntity> entries =
          Directory(resolved).listSync(followLinks: false)..sort(
            (FileSystemEntity a, FileSystemEntity b) =>
                a.path.compareTo(b.path),
          );
      for (FileSystemEntity entry in entries) {
        String name = p.basename(entry.path);
        if (!filterSources || projectSourceEntry(name)) {
          await visit(
            entry.path,
            relative.isEmpty ? name : p.join(relative, name),
            <String>{...ancestors, resolved},
          );
        }
      }
      return;
    }
    if (before.type != FileSystemEntityType.file) {
      throw FileSystemException('Unsupported source entry', origin);
    }
    Map<String, Object?> stat = <String, Object?>{
      'size': before.size,
      'modified': before.modified.microsecondsSinceEpoch,
      'mode': before.mode,
    };
    Object? known = previous[relative];
    String? hash =
        known is Map<String, Object?> &&
            known['size'] == stat['size'] &&
            known['modified'] == stat['modified'] &&
            known['mode'] == stat['mode'] &&
            known['sha256'] is String
        ? known['sha256'] as String
        : null;
    if (hash == null) {
      changed = true;
      hash = await projectFileHash(File(resolved));
      FileStat after = FileStat.statSync(resolved);
      if (after.size != before.size || after.modified != before.modified) {
        throw FileSystemException(
          'Source changed during capture; retry the build',
          origin,
        );
      }
    }
    recorded[relative] = <String, Object?>{...stat, 'sha256': hash};
    files[relative] = ProjectSourceFile(
      path: resolved,
      size: before.size,
      modified: before.modified.microsecondsSinceEpoch,
      executable: before.mode & 0x49 != 0,
      sha256: hash,
    );
  }

  await visit(originRoot, '', <String>{});
  if (cache != null && (changed || recorded.length != previous.length)) {
    cache.parent.createSync(recursive: true);
    File temporary = File('${cache.path}.$pid.tmp')
      ..writeAsStringSync(
        jsonEncode(<String, Object?>{'schema': 1, 'files': recorded}),
        flush: true,
      );
    temporary.renameSync(cache.path);
  }
  return ProjectSourceTree._(
    originRoot,
    files,
    directories,
    filtered: filterSources,
  );
}

Map<String, Object?> _readIndexCache(File? cache) {
  if (cache == null || !cache.existsSync()) return const <String, Object?>{};
  try {
    Object? saved = jsonDecode(cache.readAsStringSync());
    if (saved is Map<String, Object?> &&
        saved['schema'] == 1 &&
        saved['files'] is Map<String, Object?>) {
      return saved['files'] as Map<String, Object?>;
    }
  } on Exception {
    // A damaged or vanished cache only costs a full rehash.
  }
  return const <String, Object?>{};
}

/// Mirrors [tree] into [destination]. [installed] is updated after each copy
/// and removal, so a failed sync leaves it accurate. Only recorded paths are
/// removed, so build output survives.
Future<void> syncProjectTree(
  ProjectSourceTree tree,
  String destination, {
  Map<String, String>? installed,
}) async {
  Map<String, String> record = installed ?? <String, String>{};
  String target(String relative) =>
      relative.isEmpty ? destination : p.join(destination, relative);
  // Removal runs first: on a case-insensitive volume a case-only rename
  // shares the old path, so removing after copying would delete the copy.
  for (String relative
      in record.keys
          .where((String relative) => !tree.files.containsKey(relative))
          .toList()) {
    String path = target(relative);
    FileSystemEntityType type = FileSystemEntity.typeSync(
      path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.file ||
        type == FileSystemEntityType.link) {
      File(path).deleteSync();
    }
    record.remove(relative);
    String parent = p.dirname(relative);
    while (parent != '.' && !tree.directories.contains(parent)) {
      try {
        Directory(target(parent)).deleteSync();
      } on FileSystemException {
        break;
      }
      parent = p.dirname(parent);
    }
  }
  for (String directory in tree.directories) {
    String path = target(directory);
    FileSystemEntityType type = FileSystemEntity.typeSync(
      path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.directory) continue;
    if (type != FileSystemEntityType.notFound) _deleteEntry(path, type);
    Directory(path).createSync(recursive: true);
  }
  Map<String, ProjectSourceFile> executables = <String, ProjectSourceFile>{};
  int visited = 0;
  for (MapEntry<String, ProjectSourceFile> entry in tree.files.entries) {
    if (++visited % 128 == 0) await Future<void>.delayed(Duration.zero);
    ProjectSourceFile file = entry.value;
    String path = target(entry.key);
    if (projectInstalledCurrent(path, file, record[entry.key])) continue;
    _expectCaptured(file);
    FileSystemEntityType type = FileSystemEntity.typeSync(
      path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.notFound) _deleteEntry(path, type);
    record.remove(entry.key);
    File output = File(path);
    output.parent.createSync(recursive: true);
    await cloneProjectFile(File(file.path), output);
    _expectCaptured(file);
    if (output.lengthSync() != file.size) {
      throw ProjectSourceChangedException(file.path);
    }
    if (!Platform.isWindows && file.executable) {
      executables[entry.key] = file;
    } else {
      record[entry.key] = _installedRecord(file, output.statSync());
    }
  }
  List<String> pending = executables.keys.toList();
  for (int index = 0; index < pending.length; index += 100) {
    List<String> batch = pending.skip(index).take(100).toList();
    ProcessResult result = await Process.run('chmod', <String>[
      '755',
      for (String relative in batch) target(relative),
    ]);
    if (result.exitCode != 0) {
      throw FileSystemException(
        'Could not preserve executable source files',
        tree.root,
      );
    }
    for (String relative in batch) {
      record[relative] = _installedRecord(
        executables[relative]!,
        File(target(relative)).statSync(),
      );
    }
  }
}

/// Whether the copy at [path] is the one [record] says was installed for
/// [file]. The record holds the copy's timestamp, so a source a build task
/// rewrote in place gets copied again even at the same length.
bool projectInstalledCurrent(
  String path,
  ProjectSourceFile file,
  String? record,
) {
  if (record == null ||
      FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file) {
    return false;
  }
  FileStat copy = FileStat.statSync(path);
  return copy.size == file.size && record == _installedRecord(file, copy);
}

String _installedRecord(ProjectSourceFile file, FileStat copy) =>
    '${file.stamp}:${copy.modified.microsecondsSinceEpoch}';

/// Copies the [paths] of [tree] into [store] by content hash and returns
/// [tree] reading them from there, so later source edits cannot reach a build.
/// Throws [ProjectSourceChangedException] for a file edited since indexing.
Future<ProjectSourceTree> snapshotProjectSources(
  ProjectSourceTree tree,
  Directory store,
  Iterable<String> paths,
) async {
  store.createSync(recursive: true);
  Map<String, ProjectSourceFile> files = <String, ProjectSourceFile>{
    ...tree.files,
  };
  int visited = 0;
  for (String relative in paths) {
    if (++visited % 128 == 0) await Future<void>.delayed(Duration.zero);
    ProjectSourceFile file = tree.files[relative]!;
    File copy = File(p.join(store.path, file.sha256));
    if (!copy.existsSync()) await _snapshotFile(file, copy);
    FileStat stat = copy.statSync();
    files[relative] = ProjectSourceFile(
      path: copy.path,
      size: stat.size,
      modified: stat.modified.microsecondsSinceEpoch,
      executable: file.executable,
      sha256: file.sha256,
    );
  }
  return ProjectSourceTree._(
    tree.root,
    files,
    tree.directories,
    filtered: tree.filtered,
  );
}

Future<void> _snapshotFile(ProjectSourceFile file, File copy) async {
  File temporary = File('${copy.path}.tmp');
  try {
    if (temporary.existsSync()) temporary.deleteSync();
    _expectCaptured(file);
    await cloneProjectFile(File(file.path), temporary);
    _expectCaptured(file);
    if (temporary.lengthSync() != file.size) {
      throw ProjectSourceChangedException(file.path);
    }
    temporary.renameSync(copy.path);
  } on FileSystemException {
    // A deleted source fails the copy itself.
    _expectCaptured(file);
    rethrow;
  } finally {
    if (temporary.existsSync()) temporary.deleteSync();
  }
}

/// A source file no longer has the content its run captured.
class ProjectSourceChangedException extends FileSystemException {
  const ProjectSourceChangedException(String path)
    : super('Source changed after it was captured; retry the build', path);
}

/// Whether a file of [tree] was edited or deleted since it was captured.
bool projectSourcesChanged(ProjectSourceTree tree) =>
    tree.files.values.any((ProjectSourceFile file) => !_captured(file));

bool _captured(ProjectSourceFile file) {
  final FileStat current = FileStat.statSync(file.path);
  return current.type == FileSystemEntityType.file &&
      current.size == file.size &&
      current.modified.microsecondsSinceEpoch == file.modified;
}

void _expectCaptured(ProjectSourceFile file) {
  if (!_captured(file)) throw ProjectSourceChangedException(file.path);
}

void _deleteEntry(String path, FileSystemEntityType type) {
  if (type == FileSystemEntityType.directory) {
    Directory(path).deleteSync(recursive: true);
  } else {
    File(path).deleteSync();
  }
}

bool projectGradleScript(String relative) =>
    relative.endsWith('.gradle') || relative.endsWith('.gradle.kts');

final RegExp _dataFile = RegExp(r'[\w.-]+\.(?:json|toml|properties)\b');

/// The data files that [scripts] mention, by name.
Set<String> _namedDataFiles(Iterable<File> scripts) => <String>{
  for (File script in scripts)
    for (RegExpMatch match in _dataFile.allMatches(
      latin1.decode(script.readAsBytesSync()),
    ))
      match[0]!,
};

/// Whether a change to [relative] can change what a project declares. Data
/// files count when they sit in a Gradle folder or a script has [named] them.
bool projectDefinitionFile(
  String relative, {
  Set<String> named = const <String>{},
}) {
  List<String> parts = p.split(relative);
  String name = parts.last;
  if (projectGradleScript(name) ||
      name.endsWith('.versions.toml') ||
      name == 'gradle.properties' ||
      parts.contains('buildSrc')) {
    return true;
  }
  if (!<String>{'.json', '.toml', '.properties'}.contains(p.extension(name))) {
    return false;
  }
  return named.contains(name) ||
      parts.contains('gradle') && !parts.contains('src');
}

Future<Set<String>> _ignoredSourcePaths(Directory source) async {
  Directory current = source.absolute;
  while (FileSystemEntity.typeSync(p.join(current.path, '.git')) ==
      FileSystemEntityType.notFound) {
    if (current.parent.path == current.path) return <String>{};
    current = current.parent;
  }
  ProcessResult result = await Process.run(
    'git',
    <String>[
      'ls-files',
      '--others',
      '--ignored',
      '--exclude-standard',
      '--directory',
      '-z',
    ],
    workingDirectory: source.path,
    environment: <String, String>{...Platform.environment}
      ..remove('GIT_CONFIG_COUNT'),
    includeParentEnvironment: false,
  );
  if (result.exitCode != 0) {
    throw FileSystemException(
      'Could not read ignored source paths: ${result.stderr}',
      source.path,
    );
  }
  return <String>{
    for (String relative in (result.stdout as String).split('\u0000'))
      if (relative.isNotEmpty)
        p.normalize(p.absolute(p.join(source.path, relative))),
  };
}

Future<String> projectDefinitionHash(Directory directory) async {
  Map<String, File> files = <String, File>{};
  Future<void> visit(Directory current) async {
    List<FileSystemEntity> entries = current.listSync(followLinks: false)
      ..sort(
        (FileSystemEntity a, FileSystemEntity b) => a.path.compareTo(b.path),
      );
    for (FileSystemEntity entry in entries) {
      if (!projectSourceEntry(p.basename(entry.path))) continue;
      String relative = p.relative(entry.path, from: directory.path);
      if (entry is Directory) {
        await visit(entry);
      } else if (entry is File) {
        files[relative] = entry;
      }
    }
  }

  await visit(directory);
  Set<String> named = _namedDataFiles(<File>[
    for (MapEntry<String, File> entry in files.entries)
      if (projectGradleScript(entry.key)) entry.value,
  ]);
  return projectDigest(<String, String>{
    for (MapEntry<String, File> entry in files.entries)
      if (projectDefinitionFile(entry.key, named: named))
        entry.key: await projectFileHash(entry.value),
  });
}

String projectWorkRoot(String workspace) {
  String? override = Platform.environment['MULTIPLEXOR_BUILD_HOME'];
  String home =
      Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      Directory.systemTemp.path;
  return p.join(
    override ?? p.join(home, '.multiplexor', 'project-builds'),
    projectDigest(p.normalize(p.absolute(workspace))).substring(0, 16),
  );
}

const String projectMetadataInit = r'''
import groovy.json.JsonOutput
gradle.projectsEvaluated {
    rootProject.tasks.register('multiplexorMetadata') {
        doLast {
            if (!rootProject.ext.has('multiplexor')) {
                throw new GradleException('Project does not declare multiplexor build metadata')
            }
            println('MULTIPLEXOR_PROJECT=' + JsonOutput.toJson(rootProject.ext.multiplexor))
        }
    }
}
''';

const Map<String, String> projectBuildProperties = <String, String>{
  'paperweight.experimental.genSources': 'false',
};

Future<void> cloneProjectFile(File source, File destination) async {
  if (Platform.isMacOS) {
    Pointer<Utf8> origin = source.path.toNativeUtf8();
    Pointer<Utf8> output = destination.path.toNativeUtf8();
    try {
      if (_cloneFile(origin, output, 0) == 0) return;
    } finally {
      calloc.free(origin);
      calloc.free(output);
    }
  }
  await source.copy(destination.path);
}

final int Function(Pointer<Utf8>, Pointer<Utf8>, int) _cloneFile =
    DynamicLibrary.process().lookupFunction<
      Int32 Function(Pointer<Utf8>, Pointer<Utf8>, Uint32),
      int Function(Pointer<Utf8>, Pointer<Utf8>, int)
    >('clonefile');
