import 'dart:io';

import 'package:path/path.dart' as p;

import 'project_files.dart';
import 'project_model.dart';
import 'project_store.dart';
import 'project_workspace.dart';

const String projectSourceWorkingTree = 'working-tree';
const String projectSourceWorktree = 'worktree';
const String projectSourceBranch = 'branch';

/// Where a project's files come from: the checkout on disk, another Git
/// worktree of its repository, or the committed tree of a branch.
class ProjectSource {
  const ProjectSource._(
    this.kind,
    this.name, {
    this.path,
    this.commit,
    this.remote = false,
    this.warning,
  });

  const ProjectSource.workingTree({
    String name = '',
    String? commit,
    String? warning,
  }) : this._(projectSourceWorkingTree, name, commit: commit, warning: warning);

  ProjectSource.worktree(String path, {String name = '', String? commit})
    : this._(
        projectSourceWorktree,
        name,
        path: p.normalize(path),
        commit: commit,
      );

  ProjectSource.branch(String name, {String? commit, bool remote = false})
    : this._(
        projectSourceBranch,
        projectBranchName(name),
        commit: commit,
        remote: remote,
      );

  factory ProjectSource.fromJson(Map<String, Object?> json) {
    Object? kind = json['kind'];
    Object? name = json['name'] ?? '';
    Object? path = json['path'];
    Object? commit = json['commit'];
    Object? warning = json['warning'];
    if (name is! String ||
        (commit != null && commit is! String) ||
        (warning != null && warning is! String)) {
      throw const FormatException('Invalid project source');
    }
    return switch (kind) {
      projectSourceWorkingTree => ProjectSource.workingTree(
        name: name,
        commit: commit as String?,
        warning: warning as String?,
      ),
      projectSourceWorktree when path is String && p.isAbsolute(path) =>
        ProjectSource.worktree(path, name: name, commit: commit as String?),
      projectSourceBranch => ProjectSource.branch(
        name,
        commit: commit as String?,
        remote: json['remote'] == true,
      ),
      _ => throw FormatException('Invalid project source: $kind'),
    };
  }

  /// [projectSourceWorkingTree], [projectSourceWorktree] or
  /// [projectSourceBranch].
  final String kind;

  /// The branch name; for a worktree or the working tree, the branch checked
  /// out there, or `detached`.
  final String name;

  /// A worktree's directory.
  final String? path;

  /// The full commit the source resolved to, when known.
  final String? commit;

  /// A remote-tracking branch with no local branch of the same name.
  final bool remote;

  /// Why a saved selection was replaced by the working tree.
  final String? warning;

  bool get isWorkingTree => kind == projectSourceWorkingTree;

  String? get shortCommit =>
      commit?.substring(0, commit!.length < 9 ? commit!.length : 9);

  /// A folder-safe identity of the selection; empty for the working tree.
  String get key {
    if (isWorkingTree) return '';
    String identity = kind == projectSourceBranch ? name : path!;
    String readable = (kind == projectSourceBranch ? name : p.basename(path!))
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9._-]+'), '-')
        .replaceAll(RegExp(r'^[-.]+|-+$'), '');
    if (readable.length > 40) readable = readable.substring(0, 40);
    return '$kind-${readable.isEmpty ? 'source' : readable}-'
        '${projectDigest(identity).substring(0, 8)}';
  }

  /// A short description such as `branch release/1.2 4f2c1a9e0`.
  String get label => <String>[
    isWorkingTree ? 'working tree' : kind,
    if (kind == projectSourceWorktree) path!,
    if (name.isNotEmpty) name,
    ?shortCommit,
  ].join(' ');

  /// Whether [other] picks the same branch, worktree or working tree.
  bool sameSelection(ProjectSource other) =>
      kind == other.kind &&
      (kind != projectSourceBranch || name == other.name) &&
      (kind != projectSourceWorktree || path == other.path);

  /// The saved form: what to build, without the resolved commit.
  ProjectSource get selection => switch (kind) {
    projectSourceWorktree => ProjectSource.worktree(path!),
    projectSourceBranch => ProjectSource.branch(name),
    _ => const ProjectSource.workingTree(),
  };

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    'name': name,
    'path': ?path,
    'commit': ?commit,
    'shortCommit': ?shortCommit,
    if (remote) 'remote': true,
    'key': key,
    'warning': ?warning,
  };
}

/// Rejects branch names Git would refuse or read as an option.
String projectBranchName(String value) {
  if (value.isEmpty ||
      value.startsWith('-') ||
      value.startsWith('/') ||
      value.endsWith('/') ||
      value.endsWith('.lock') ||
      value.contains('..') ||
      value.contains('@{') ||
      value.contains('//') ||
      RegExp(r'[\x00-\x20~^:?*\[\\\x7f]').hasMatch(value)) {
    throw FormatException('Invalid branch name: $value');
  }
  return value;
}

/// The folder holding a project's workspaces, retained artifacts or branch
/// checkout for [source], a [ProjectSource.key].
String projectSourceFolder(String project, String source) {
  projectIdentifier(project);
  if (source.isEmpty) return project;
  if (!RegExp(r'^[a-z][a-z0-9._-]*$').hasMatch(source)) {
    throw FormatException('Invalid project source key: $source');
  }
  return '$project@$source';
}

/// The project and source key of a [projectSourceFolder] name.
(String, String) projectSourceFolderParts(String folder) {
  int at = folder.indexOf('@');
  return at < 0
      ? (folder, '')
      : (folder.substring(0, at), folder.substring(at + 1));
}

class ProjectWorktree {
  const ProjectWorktree(this.path, this.head, this.branch);
  final String path;
  final String? head;

  /// The short branch name, or null when detached.
  final String? branch;
}

/// The Git repository holding a project directory. Every command only reads.
class ProjectRepository {
  ProjectRepository._(this.top, this.prefix);

  /// The top of the checkout the project directory sits in.
  final String top;

  /// The project directory below [top], `''` when it is the top.
  final String prefix;

  static Future<ProjectRepository?> open(String directory) async {
    if (!Directory(directory).existsSync()) return null;
    ProcessResult? result = await _git(<String>[
      'rev-parse',
      '--show-toplevel',
      '--show-prefix',
    ], directory);
    if (result == null || result.exitCode != 0) return null;
    List<String> lines = (result.stdout as String).split('\n');
    String top = lines.first.trim();
    if (top.isEmpty) return null;
    String prefix = lines.length > 1 ? lines[1].trim() : '';
    while (prefix.endsWith('/')) {
      prefix = prefix.substring(0, prefix.length - 1);
    }
    return ProjectRepository._(_resolved(top), prefix);
  }

  /// The project directory inside a checkout of this repository at [root].
  String directoryIn(String root) =>
      prefix.isEmpty ? root : p.join(root, prefix);

  Future<String?> head() => _commit('HEAD');

  Future<String?> currentBranch() async {
    ProcessResult? result = await _git(<String>[
      'symbolic-ref',
      '-q',
      '--short',
      'HEAD',
    ], top);
    if (result == null || result.exitCode != 0) return null;
    String branch = (result.stdout as String).trim();
    return branch.isEmpty ? null : branch;
  }

  /// Linked and main worktrees that still exist, the [top] checkout included.
  Future<List<ProjectWorktree>> worktrees() async {
    ProcessResult? result = await _git(<String>[
      'worktree',
      'list',
      '--porcelain',
    ], top);
    if (result == null || result.exitCode != 0) return <ProjectWorktree>[];
    List<ProjectWorktree> found = <ProjectWorktree>[];
    for (String block in (result.stdout as String).split('\n\n')) {
      String? path;
      String? head;
      String? branch;
      bool usable = true;
      for (String line in block.split('\n')) {
        if (line.startsWith('worktree ')) path = line.substring(9);
        if (line.startsWith('HEAD ')) head = line.substring(5).trim();
        if (line.startsWith('branch ')) {
          branch = line.substring(7).trim().replaceFirst('refs/heads/', '');
        }
        if (line == 'bare' || line.startsWith('prunable')) usable = false;
      }
      if (path == null || !usable || !Directory(path).existsSync()) continue;
      found.add(ProjectWorktree(_resolved(path), head, branch));
    }
    return found;
  }

  /// Local branches, then remote-tracking branches with no local namesake.
  Future<List<ProjectSource>> branches() async {
    ProcessResult? result = await _git(<String>[
      'for-each-ref',
      '--format=%(refname)%09%(objectname)',
      'refs/heads',
      'refs/remotes',
    ], top);
    if (result == null || result.exitCode != 0) return <ProjectSource>[];
    Map<String, String> local = <String, String>{};
    Map<String, String> remote = <String, String>{};
    for (String line in (result.stdout as String).split('\n')) {
      List<String> parts = line.split('\t');
      if (parts.length != 2) continue;
      if (parts.first.startsWith('refs/heads/')) {
        local[parts.first.substring(11)] = parts.last;
      } else if (parts.first.startsWith('refs/remotes/') &&
          !parts.first.endsWith('/HEAD')) {
        remote[parts.first.substring(13)] = parts.last;
      }
    }
    List<ProjectSource> sources = <ProjectSource>[];
    for (MapEntry<String, String> entry in local.entries) {
      ProjectSource? source = _branchSource(entry.key, entry.value, false);
      if (source != null) sources.add(source);
    }
    for (MapEntry<String, String> entry in remote.entries) {
      int slash = entry.key.indexOf('/');
      if (slash > 0 && local.containsKey(entry.key.substring(slash + 1))) {
        continue;
      }
      ProjectSource? source = _branchSource(entry.key, entry.value, true);
      if (source != null) sources.add(source);
    }
    return sources;
  }

  /// The branch [name], local first, then remote-tracking; null when gone.
  Future<ProjectSource?> branch(String name) async {
    projectBranchName(name);
    String? local = await _commit('refs/heads/$name');
    if (local != null) return ProjectSource.branch(name, commit: local);
    String? remote = await _commit('refs/remotes/$name');
    return remote == null
        ? null
        : ProjectSource.branch(name, commit: remote, remote: true);
  }

  Future<String?> _commit(String ref) async {
    ProcessResult? result = await _git(<String>[
      'rev-parse',
      '--verify',
      '--quiet',
      '$ref^{commit}',
    ], top);
    if (result == null || result.exitCode != 0) return null;
    String commit = (result.stdout as String).trim();
    return RegExp(r'^[0-9a-f]{40,64}$').hasMatch(commit) ? commit : null;
  }

  static ProjectSource? _branchSource(String name, String commit, bool remote) {
    try {
      return ProjectSource.branch(name, commit: commit, remote: remote);
    } on FormatException {
      return null;
    }
  }
}

/// The sources a project can build from: its working tree first, then other
/// worktrees of its repository, then branches. A directory outside Git offers
/// only the working tree.
Future<List<ProjectSource>> projectSourceChoices(BuildProject project) async {
  ProjectRepository? repository = await ProjectRepository.open(
    project.directory,
  );
  if (repository == null) {
    return <ProjectSource>[const ProjectSource.workingTree()];
  }
  return <ProjectSource>[
    await _workingTree(repository),
    for (ProjectWorktree worktree in await repository.worktrees())
      if (worktree.path != repository.top &&
          Directory(repository.directoryIn(worktree.path)).existsSync())
        ProjectSource.worktree(
          worktree.path,
          name: worktree.branch ?? 'detached',
          commit: worktree.head,
        ),
    ...await repository.branches(),
  ];
}

/// Resolves [selection] for [project] to what exists now, with its commit. A
/// worktree or branch that is gone resolves to the working tree with a
/// [ProjectSource.warning].
Future<ProjectSource> resolveProjectSource(
  BuildProject project,
  ProjectSource selection,
) async {
  ProjectRepository? repository = await ProjectRepository.open(
    project.directory,
  );
  if (repository == null) {
    return selection.isWorkingTree
        ? const ProjectSource.workingTree()
        : ProjectSource.workingTree(
            warning:
                '${project.directory} is not a Git repository; building the working tree',
          );
  }
  ProjectSource? found = await _find(repository, selection);
  if (found != null) return found;
  ProjectSource fallback = await _workingTree(repository);
  return ProjectSource.workingTree(
    name: fallback.name,
    commit: fallback.commit,
    warning: selection.kind == projectSourceBranch
        ? 'Branch ${selection.name} no longer exists; building the working tree'
        : 'Worktree ${selection.path} no longer exists; building the working tree',
  );
}

/// The source named on the command line, which must exist. [worktree] matches
/// a worktree's directory or its branch.
Future<ProjectSource> projectSourceRequest(
  BuildProject project, {
  bool workingTree = false,
  String? branch,
  String? worktree,
}) async {
  int chosen = (workingTree ? 1 : 0) + (branch == null ? 0 : 1);
  chosen += worktree == null ? 0 : 1;
  if (chosen != 1) {
    throw const FormatException(
      'Choose --working-tree, --branch or --worktree',
    );
  }
  ProjectRepository? repository = await ProjectRepository.open(
    project.directory,
  );
  if (workingTree) {
    return repository == null
        ? const ProjectSource.workingTree()
        : _workingTree(repository);
  }
  if (repository == null) {
    throw FormatException('${project.name} is not in a Git repository');
  }
  if (branch != null) {
    return await repository.branch(branch) ??
        (throw FormatException('${project.name} has no branch $branch'));
  }
  String wanted = _resolved(p.absolute(worktree!));
  for (ProjectWorktree candidate in await repository.worktrees()) {
    if (candidate.path == repository.top) continue;
    if (candidate.path == wanted || candidate.branch == worktree) {
      if (!Directory(repository.directoryIn(candidate.path)).existsSync()) {
        throw FormatException(
          'Worktree ${candidate.path} has no ${repository.prefix}',
        );
      }
      return ProjectSource.worktree(
        candidate.path,
        name: candidate.branch ?? 'detached',
        commit: candidate.head,
      );
    }
  }
  throw FormatException('${project.name} has no worktree $worktree');
}

Future<ProjectSource?> _find(
  ProjectRepository repository,
  ProjectSource selection,
) async {
  switch (selection.kind) {
    case projectSourceBranch:
      return repository.branch(selection.name);
    case projectSourceWorktree:
      for (ProjectWorktree worktree in await repository.worktrees()) {
        if (worktree.path != repository.top &&
            worktree.path == _resolved(selection.path!) &&
            Directory(repository.directoryIn(worktree.path)).existsSync()) {
          return ProjectSource.worktree(
            worktree.path,
            name: worktree.branch ?? 'detached',
            commit: worktree.head,
          );
        }
      }
      return null;
    default:
      return _workingTree(repository);
  }
}

Future<ProjectSource> _workingTree(ProjectRepository repository) async {
  String? head = await repository.head();
  return ProjectSource.workingTree(
    name: await repository.currentBranch() ?? (head == null ? '' : 'detached'),
    commit: head,
  );
}

/// Where a build reads a project's files for a resolved [source].
class ProjectSourceOrigin {
  const ProjectSourceOrigin({
    required this.source,
    required this.directory,
    required this.boundary,
    this.gitDirectory,
    this.gitHead,
  });

  final ProjectSource source;

  /// The project directory to capture.
  final String directory;

  /// Links in [directory] must stay inside this directory.
  final String boundary;

  /// The repository a build workspace clones for history, with the commit
  /// to give it; null when the project is outside a repository.
  final String? gitDirectory;
  final String? gitHead;
}

/// Resolves [selection] and readies its files: a worktree is read in place,
/// a branch is checked out into a Multiplexor directory. The user's checkout,
/// index and worktree list are never changed.
Future<ProjectSourceOrigin> prepareProjectSource(
  ProjectStore store,
  BuildProject project,
  ProjectSource selection,
) async {
  ProjectSource source = await resolveProjectSource(project, selection);
  switch (source.kind) {
    case projectSourceWorktree:
      ProjectRepository repository = (await ProjectRepository.open(
        project.directory,
      ))!;
      String directory = repository.directoryIn(source.path!);
      return ProjectSourceOrigin(
        source: source,
        directory: directory,
        boundary: source.path!,
        gitDirectory: source.path,
        gitHead: source.commit,
      );
    case projectSourceBranch:
      ProjectRepository repository = (await ProjectRepository.open(
        project.directory,
      ))!;
      String tree = await checkoutProjectBranch(
        store,
        project.id,
        source,
        repository,
        inputs: [
          for (final input in project.sourceInputs)
            if (p.isWithin(repository.top, p.join(project.sourceRoot, input)))
              p.relative(
                p.join(project.sourceRoot, input),
                from: repository.top,
              ),
        ],
      );
      return ProjectSourceOrigin(
        source: source,
        directory: repository.directoryIn(tree),
        boundary: tree,
        gitDirectory: repository.top,
        gitHead: source.commit,
      );
    default:
      final repository = await ProjectRepository.open(project.directory);
      return ProjectSourceOrigin(
        source: source,
        directory: project.directory,
        boundary: project.sourceRoot,
        gitDirectory: repository?.top,
        gitHead: repository == null ? null : await repository.head(),
      );
  }
}

/// Version tasks can read tags that change without modifying any source file.
Future<String?> projectTagFingerprint(String? directory) async {
  if (directory == null) return null;
  final refs = await _git(['show-ref', '--tags'], directory);
  return refs?.exitCode == 0 ? projectDigest(refs!.stdout) : null;
}

/// Materializes only the repository paths consumed by this project. The
/// private clone owns its index and shares objects with the source repository.
Future<String> checkoutProjectBranch(
  ProjectStore store,
  String project,
  ProjectSource source,
  ProjectRepository repository, {
  List<String> inputs = const [],
}) async {
  final commit =
      source.commit ??
      (throw StateError('Branch ${source.name} has no resolved commit'));
  final root = store.sourceCheckout(project, source.key);
  final tree = p.join(root.path, 'tree');
  final state = File(p.join(root.path, 'state.json'));
  final paths = {repository.prefix, ...inputs}.toList()..sort();
  final selection = projectDigest([repository.top, paths]);
  Map<String, Object?> previous = {};
  if (state.existsSync()) {
    try {
      previous = projectReadJson(state);
    } on FormatException {
      // Rebuild an interrupted or obsolete checkout.
    }
  }
  final reusable =
      previous['selection'] == selection &&
      Directory(p.join(tree, '.git')).existsSync();
  if (reusable && previous['commit'] == commit) return tree;
  Future<void> git(String cwd, List<String> args) async {
    final result = await _git(args, cwd);
    if (result == null || result.exitCode != 0) {
      throw ProcessException(
        'git',
        args,
        result?.stderr.toString() ?? 'git unavailable',
      );
    }
  }

  root.createSync(recursive: true);
  // Invalidate before changing files. An interrupted update must never be
  // mistaken for the last successfully materialized commit.
  if (state.existsSync()) state.deleteSync();
  if (!reusable) {
    store.discard(Directory(tree));
    await git(root.path, [
      'clone',
      '--quiet',
      '--shared',
      '--no-checkout',
      '--',
      repository.top,
      tree,
    ]);
    if (repository.prefix.isNotEmpty) {
      // Non-cone patterns also support individual declared input files.
      String pattern(String path) {
        final escaped = p.split(path).join('/').split('').map((character) {
          return r'\*?[] '.contains(character) ? '\\$character' : character;
        }).join();
        return '/$escaped';
      }

      await git(tree, [
        'sparse-checkout',
        'set',
        '--no-cone',
        '--',
        ...paths.map(pattern),
      ]);
    }
  }
  await git(tree, [
    '-c',
    'advice.detachedHead=false',
    'checkout',
    '--detach',
    '--force',
    commit,
  ]);
  await git(tree, ['clean', '-ffdx']);
  projectAtomicJson(state, {
    'schema': 2,
    'selection': selection,
    'branch': source.name,
    'commit': commit,
    'checkedOutAt': DateTime.now().toUtc().toIso8601String(),
  });
  return tree;
}

/// Discards branch checkouts that no workspace builds from any more, except
/// the [inUse] folders.
void pruneProjectCheckouts(ProjectStore store, Set<String> inUse) {
  Directory root = store.checkoutsDirectory;
  if (!root.existsSync()) return;
  for (Directory checkout in root.listSync().whereType<Directory>()) {
    String folder = p.basename(checkout.path);
    if (inUse.contains(folder)) continue;
    Directory workspaces = Directory(
      p.join(store.workspacesDirectory.path, folder),
    );
    if (workspaces.existsSync() &&
        workspaces.listSync().whereType<Directory>().isNotEmpty) {
      continue;
    }
    store.discard(checkout);
  }
}

/// Saved source selections and the target declarations read from sources
/// other than the working tree.
class ProjectSourceState {
  ProjectSourceState(this.store);

  final ProjectStore store;

  /// The saved selection of [project]; the working tree when none is saved.
  ProjectSource selection(String project) =>
      store.sourceSelections()[project] ?? const ProjectSource.workingTree();

  /// Saves [source] for [project]; the working tree clears the entry.
  Future<void> select(String project, ProjectSource source) =>
      store.locked(() async {
        Map<String, ProjectSource> saved = <String, ProjectSource>{
          ...store.sourceSelections(),
        };
        if (source.isWorkingTree) {
          saved.remove(projectIdentifier(project));
        } else {
          saved[projectIdentifier(project)] = source.selection;
        }
        projectAtomicJson(store.sourcesFile, <String, Object?>{
          'schema': 1,
          'selections': <String, Object?>{
            for (MapEntry<String, ProjectSource> entry in saved.entries)
              entry.key: entry.value.toJson(),
          },
        });
      });

  /// The declaration last read from [project]'s source [key], or null.
  BuildProject? declaration(String project, String key) {
    if (key.isEmpty) return null;
    Object? saved = _declarations()[projectSourceFolder(project, key)];
    if (saved is! Map<String, Object?>) return null;
    try {
      return BuildProject.fromJson(saved);
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  /// Keeps [declared], read from the source [key], apart from the catalog.
  Future<void> saveDeclaration(String key, BuildProject declared) =>
      store.locked(() async {
        projectAtomicJson(store.sourceDeclarationsFile, <String, Object?>{
          'schema': 1,
          'declarations': <String, Object?>{
            ..._declarations(),
            projectSourceFolder(declared.id, key): declared
                .withSource(null)
                .toJson(),
          },
        });
      });

  Map<String, Object?> _declarations() {
    try {
      Map<String, Object?> saved = projectReadJson(
        store.sourceDeclarationsFile,
      );
      Object? declarations = saved['declarations'];
      return saved['schema'] == 1 && declarations is Map<String, Object?>
          ? declarations
          : <String, Object?>{};
    } on FormatException {
      return <String, Object?>{};
    } on FileSystemException {
      return <String, Object?>{};
    }
  }
}

Future<ProcessResult?> _git(
  List<String> arguments,
  String directory, {
  Map<String, String>? environment,
}) async {
  try {
    return await Process.run(
      'git',
      arguments,
      workingDirectory: directory,
      environment: environment ?? projectGitEnvironment(),
      includeParentEnvironment: false,
    );
  } on ProcessException {
    return null;
  }
}

String _resolved(String path) {
  try {
    return Directory(path).resolveSymbolicLinksSync();
  } on FileSystemException {
    return p.normalize(path);
  }
}

/// The sources a project can build from, as `projects sources` lists them.
class ProjectSourceListing {
  const ProjectSourceListing({
    required this.project,
    required this.selection,
    required this.current,
    required this.choices,
  });

  final String project;

  /// What was saved with `projects source`.
  final ProjectSource selection;

  /// What [selection] resolves to now; the working tree with a warning when
  /// the saved worktree or branch is gone.
  final ProjectSource current;

  /// The working tree, then other worktrees, then branches.
  final List<ProjectSource> choices;

  Map<String, Object?> toJson() => <String, Object?>{
    'project': project,
    'selection': selection.toJson(),
    'current': current.toJson(),
    'sources': <Object?>[
      for (ProjectSource choice in choices)
        <String, Object?>{
          ...choice.toJson(),
          if (choice.sameSelection(current)) 'selected': true,
        },
    ],
  };
}
