import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../../utils/delete_path.dart';
import 'project_files.dart';
import 'project_process.dart';
import 'project_source.dart';
import 'project_store.dart';

/// A persistent build directory for one target built from one source. Sources
/// are synced into [tree] before each build; Gradle's output and state stay
/// between builds.
class ProjectWorkspace {
  ProjectWorkspace(this.store, this.project, this.target, {this.source = ''});

  final ProjectStore store;
  final String project;
  final String target;

  /// The [ProjectSource.key] the workspace builds; empty for the working tree.
  final String source;

  /// The folder under the workspaces directory, shared by the source's targets.
  String get folder => projectSourceFolder(project, source);

  Directory get root =>
      Directory(p.join(store.workspacesDirectory.path, folder, target));
  String get tree => p.join(root.path, 'tree');
  File get _stateFile => File(p.join(root.path, 'state.json'));

  /// Mirrors each source tree to its path under [tree]. Trees from earlier
  /// builds that are no longer listed are removed with their build output.
  Future<void> sync(Map<String, ProjectSourceTree> trees) async {
    Map<String, Map<String, String>> previous = installedTrees();
    for (String key in previous.keys) {
      if (!trees.containsKey(key)) await deletePath(p.join(tree, key));
    }
    Map<String, Map<String, String>> installed = <String, Map<String, String>>{
      for (String key in trees.keys) key: previous[key] ?? <String, String>{},
    };
    try {
      for (MapEntry<String, ProjectSourceTree> entry in trees.entries) {
        await syncProjectTree(
          entry.value,
          p.join(tree, entry.key),
          installed: installed[entry.key],
        );
      }
    } finally {
      writeState(trees: installed);
    }
  }

  /// What the last sync installed, per source path under [tree].
  Map<String, Map<String, String>> installedTrees() {
    Object? trees = readState()['trees'];
    return <String, Map<String, String>>{
      if (trees is Map<String, Object?>)
        for (MapEntry<String, Object?> entry in trees.entries)
          if (entry.value case Map<String, Object?> files)
            entry.key: files.map(
              (String key, Object? value) => MapEntry(key, '$value'),
            ),
    };
  }

  /// Gives the synced source at [relativePath] a Git directory at [head] that
  /// shares the source's objects. [tags] is the source's
  /// [projectTagFingerprint]. Returns a note when Git is unavailable.
  Future<String?> attachGit(
    String source,
    String relativePath,
    String head, {
    String? tags,
  }) async {
    String directory = p.join(tree, relativePath);
    String git = p.join(directory, '.git');
    if (await _gitCurrent(directory, head, tags)) return null;
    String failure = '';
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        if (FileSystemEntity.typeSync(git, followLinks: false) ==
            FileSystemEntityType.notFound) {
          await _clone(source, git, relativePath);
        }
        await _git(<String>[
          'fetch',
          '-q',
          '--prune',
          '--prune-tags',
          '--tags',
          '--force',
          'origin',
        ], directory);
        await _git(<String>['reset', '-q', '--mixed', head], directory);
        return null;
      } on ProcessException catch (error) {
        failure = error.message;
        await deletePath(git);
      }
    }
    return 'Git history is unavailable in the build workspace: $failure';
  }

  Future<bool> _gitCurrent(String directory, String head, String? tags) async {
    // Without an index every file would look deleted to the build.
    if (!File(p.join(directory, '.git', 'index')).existsSync()) return false;
    ProjectToolResult? refs = await runProjectTool(
      'git',
      <String>['show-ref', '--head'],
      workingDirectory: directory,
      environment: projectGitEnvironment(),
      timeout: const Duration(seconds: 30),
    );
    if (refs == null || refs.exitCode != 0) return false;
    List<String> lines = refs.output.trim().split('\n');
    String tagged = lines
        .where((String line) => line.contains(' refs/tags/'))
        .map((String line) => '$line\n')
        .join();
    return lines.contains('$head HEAD') &&
        (tagged.isEmpty ? null : projectDigest(tagged)) == tags;
  }

  Future<void> _clone(String source, String git, String relativePath) async {
    // Sources are cloned at the same time, so each needs its own staging.
    String staging = p.join(
      root.path,
      'git-clone-${projectDigest(relativePath).substring(0, 16)}',
    );
    await deletePath(staging);
    try {
      await _git(<String>[
        'clone',
        '-q',
        '--shared',
        '--no-checkout',
        source,
        staging,
      ], root.path);
      Directory(p.join(staging, '.git')).renameSync(git);
    } finally {
      await deletePath(staging);
    }
  }

  // Refresh the size during eviction. A directory walk here would hold the
  // target's allocation after Gradle has already exited.
  void recordBuild() => writeState(builtAt: DateTime.now().toUtc());

  void writeState({
    DateTime? builtAt,
    int? sizeBytes,
    Map<String, Object?>? trees,
  }) {
    Map<String, Object?> state = readState();
    projectAtomicJson(_stateFile, <String, Object?>{
      'schema': 1,
      'project': project,
      'target': target,
      'builtAt': builtAt?.toIso8601String() ?? state['builtAt'],
      'sizeBytes': sizeBytes ?? (builtAt == null ? state['sizeBytes'] : null),
      'trees': trees ?? state['trees'] ?? <String, Object?>{},
    });
  }

  Map<String, Object?> readState() {
    if (!_stateFile.existsSync()) return <String, Object?>{};
    try {
      Map<String, Object?> state = projectReadJson(_stateFile);
      return state['schema'] == 1 ? state : <String, Object?>{};
    } on FormatException {
      return <String, Object?>{};
    } on FileSystemException {
      return <String, Object?>{};
    }
  }
}

/// The commit checked out in [source] when it is the top of a Git
/// repository; null otherwise. Only reads the repository.
Future<String?> projectGitHead(String source) async {
  ProjectToolResult? result = await runProjectTool(
    'git',
    <String>['rev-parse', '--show-toplevel', 'HEAD'],
    workingDirectory: source,
    environment: projectGitEnvironment(),
    timeout: const Duration(seconds: 30),
  );
  if (result == null || result.exitCode != 0) return null;
  List<String> lines = result.output.trim().split('\n');
  if (lines.length != 2) return null;
  try {
    if (Directory(lines.first.trim()).resolveSymbolicLinksSync() !=
        Directory(source).resolveSymbolicLinksSync()) {
      return null;
    }
  } on FileSystemException {
    return null;
  }
  String head = lines.last.trim();
  return RegExp(r'^[0-9a-f]{40,64}$').hasMatch(head) ? head : null;
}

Future<void> _git(List<String> arguments, String directory) async {
  ProjectToolResult? result = await runProjectTool(
    'git',
    arguments,
    workingDirectory: directory,
    environment: projectGitEnvironment(),
    timeout: const Duration(minutes: 5),
  );
  if (result == null || result.exitCode != 0) {
    throw ProcessException(
      'git',
      arguments,
      result?.output.trim() ?? 'git is not installed',
      result?.exitCode ?? -1,
    );
  }
}

/// Inherited Git variables could point commands at another repository.
Map<String, String> projectGitEnvironment() =>
    <String, String>{...Platform.environment, 'GIT_OPTIONAL_LOCKS': '0'}
      ..removeWhere(
        (String key, String _) => <String>{
          'GIT_CONFIG_COUNT',
          'GIT_DIR',
          'GIT_WORK_TREE',
          'GIT_INDEX_FILE',
          'GIT_OBJECT_DIRECTORY',
          'GIT_ALTERNATE_OBJECT_DIRECTORIES',
        }.contains(key),
      );

class _WorkspaceUsage {
  _WorkspaceUsage(this.key, this.directory, this.builtAt, this.size);
  final String key;
  final Directory directory;
  final DateTime builtAt;
  final int size;
}

/// Evicts least recently built workspaces outside [inUse] until they fit in
/// [capBytes] and the disk keeps [floorBytes] free. Keys are
/// `folder/target` with [ProjectWorkspace.folder]. Returns evicted keys.
Future<List<String>> evictProjectWorkspaces(
  ProjectStore store, {
  required int capBytes,
  required int floorBytes,
  Set<String> inUse = const <String>{},
  Future<int?> Function(String path) freeBytes = projectFreeBytes,
}) async {
  Directory root = store.workspacesDirectory;
  if (!store.workDirectory.existsSync()) return <String>[];
  List<_WorkspaceUsage> usage = <_WorkspaceUsage>[];
  for (Directory folder
      in root.existsSync()
          ? root.listSync().whereType<Directory>()
          : <Directory>[]) {
    (String, String) owner = projectSourceFolderParts(p.basename(folder.path));
    for (Directory target in folder.listSync().whereType<Directory>()) {
      ProjectWorkspace workspace = ProjectWorkspace(
        store,
        owner.$1,
        p.basename(target.path),
        source: owner.$2,
      );
      Map<String, Object?> state = workspace.readState();
      Object? built = state['builtAt'];
      Object? size = state['sizeBytes'];
      if (size is! int) {
        size = await projectDiskUsage(target.path);
        if (workspace.readState()['builtAt'] == built && target.existsSync()) {
          workspace.writeState(sizeBytes: size);
        }
      }
      usage.add(
        _WorkspaceUsage(
          '${workspace.folder}/${workspace.target}',
          target,
          (built is String ? DateTime.tryParse(built) : null) ??
              DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          size,
        ),
      );
    }
  }
  final checkouts = store.checkoutsDirectory;
  if (checkouts.existsSync()) {
    for (final checkout in checkouts.listSync().whereType<Directory>()) {
      final folder = p.basename(checkout.path);
      final stateFile = File(p.join(checkout.path, 'state.json'));
      Map<String, Object?> state = {};
      if (stateFile.existsSync()) {
        try {
          state = projectReadJson(stateFile);
        } on FormatException {
          // An interrupted checkout can still be measured and evicted.
        }
      }
      var size = state['sizeBytes'];
      if (size is! int) {
        size = await projectDiskUsage(checkout.path);
        if (state.isNotEmpty) {
          projectAtomicJson(stateFile, {...state, 'sizeBytes': size});
        }
      }
      usage.add(
        _WorkspaceUsage(
          'checkouts/$folder',
          checkout,
          DateTime.tryParse('${state['checkedOutAt']}') ??
              checkout.statSync().modified,
          size,
        ),
      );
    }
  }
  usage.sort(
    (_WorkspaceUsage a, _WorkspaceUsage b) => a.builtAt.compareTo(b.builtAt),
  );
  int total = usage.fold(0, (int sum, _WorkspaceUsage item) => sum + item.size);
  int? free = await freeBytes(store.workDirectory.path);
  List<String> evicted = <String>[];
  for (_WorkspaceUsage item in usage) {
    if (total <= capBytes && (free == null || free >= floorBytes)) break;
    if (inUse.contains(item.key)) continue;
    if (item.key.startsWith('checkouts/') &&
        inUse.any((key) => key.startsWith('${p.basename(item.key)}/'))) {
      continue;
    }
    store.discard(item.directory);
    total -= item.size;
    if (free != null) free += item.size;
    evicted.add(item.key);
  }
  return evicted;
}

/// Bytes used under [path]; `du` keeps large build trees off the event loop.
Future<int> projectDiskUsage(String path) async {
  if (!Platform.isWindows) {
    ProjectToolResult? result = await runProjectTool('du', <String>[
      '-sk',
      path,
    ], timeout: const Duration(minutes: 2));
    int? kib = result == null || result.exitCode != 0
        ? null
        : int.tryParse(result.output.trim().split(RegExp(r'\s+')).first);
    if (kib != null) return kib * 1024;
  }
  int total = 0;
  if (!Directory(path).existsSync()) return 0;
  await for (FileSystemEntity entry in Directory(
    path,
  ).list(recursive: true, followLinks: false)) {
    if (entry is File) total += entry.lengthSync();
  }
  return total;
}

/// Free bytes on the volume holding [path], or null where `df` is missing.
Future<int?> projectFreeBytes(String path) async {
  if (Platform.isWindows) {
    final directory = p.absolute(path).toNativeUtf16(allocator: calloc);
    final available = calloc<Uint64>();
    try {
      return _windowsFreeDisk(directory, available, nullptr, nullptr) == 0
          ? null
          : available.value;
    } finally {
      calloc.free(directory);
      calloc.free(available);
    }
  }
  ProjectToolResult? result = await runProjectTool('df', <String>['-Pk', path]);
  if (result == null || result.exitCode != 0) return null;
  List<String> lines = result.output.trim().split('\n');
  if (lines.length < 2) return null;
  List<String> columns = lines.last.trim().split(RegExp(r'\s+'));
  int? kib = columns.length >= 4 ? int.tryParse(columns[3]) : null;
  return kib == null ? null : kib * 1024;
}

final _windowsFreeDisk = DynamicLibrary.open('kernel32.dll')
    .lookupFunction<
      Int32 Function(
        Pointer<Utf16>,
        Pointer<Uint64>,
        Pointer<Uint64>,
        Pointer<Uint64>,
      ),
      int Function(
        Pointer<Utf16>,
        Pointer<Uint64>,
        Pointer<Uint64>,
        Pointer<Uint64>,
      )
    >('GetDiskFreeSpaceExW');
