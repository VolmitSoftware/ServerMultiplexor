import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../../utils/async_work_pool.dart';
import 'pterodactyl_transfer_models.dart';

final class PterodactylTransferFileEntry {
  const PterodactylTransferFileEntry({
    required this.path,
    required this.sourcePath,
    required this.size,
    required this.sha256,
  });

  final String path;
  final String sourcePath;
  final int size;
  final String sha256;
}

final class PterodactylTransferFileManifest {
  PterodactylTransferFileManifest({
    required this.rootPath,
    required Map<String, PterodactylTransferFileEntry> files,
    required Set<String> directories,
    required Set<String> excludedContentDirectories,
  }) : files = Map<String, PterodactylTransferFileEntry>.unmodifiable(files),
       directories = Set<String>.unmodifiable(directories),
       excludedContentDirectories = Set<String>.unmodifiable(
         excludedContentDirectories,
       );

  final String rootPath;
  final Map<String, PterodactylTransferFileEntry> files;
  final Set<String> directories;

  /// Included directories that contain at least one excluded descendant.
  ///
  /// Mirror keeps these directories when their excluded content is the only
  /// thing preventing removal. Directory deltas below them remain independent.
  final Set<String> excludedContentDirectories;

  /// Excluded-only branches do not exist in the transferred snapshot. Parents
  /// of included files or genuinely empty directories still travel with them.
  late final Set<String> transferableDirectories = Set<String>.unmodifiable(
    _computeTransferableDirectories(),
  );

  Set<String> _computeTransferableDirectories() {
    final Set<String> included = directories.difference(
      excludedContentDirectories,
    );
    for (final String path in <String>[...files.keys, ...included]) {
      String ancestor = p.posix.dirname(path);
      while (ancestor != '.') {
        if (directories.contains(ancestor)) included.add(ancestor);
        ancestor = p.posix.dirname(ancestor);
      }
    }
    return included;
  }

  String get fingerprint {
    final StringBuffer buffer = StringBuffer();
    final List<String> directoryPaths = transferableDirectories.toList()
      ..sort();
    for (final String path in directoryPaths) {
      buffer
        ..write('d\u0000')
        ..write(path)
        ..write('\n');
    }
    final List<String> filePaths = files.keys.toList()..sort();
    for (final String path in filePaths) {
      final PterodactylTransferFileEntry entry = files[path]!;
      buffer
        ..write('f\u0000')
        ..write(path)
        ..write('\u0000')
        ..write(entry.size)
        ..write('\u0000')
        ..write(entry.sha256)
        ..write('\n');
    }
    return sha256.convert(utf8.encode(buffer.toString())).toString();
  }
}

typedef PterodactylTransferPathExclusion = bool Function(String relativePath);
typedef PterodactylTransferFileHasher = Future<String> Function(File file);
typedef _TransferScanFile = ({String relativePath, String sourcePath});

/// Deterministic file manifest and staged-copy implementation.
final class PterodactylTransferFileEngine {
  const PterodactylTransferFileEngine({
    PterodactylTransferFileHasher? fileHasher,
  }) : _fileHasher = fileHasher;

  final PterodactylTransferFileHasher? _fileHasher;

  Future<PterodactylTransferFileManifest> scan(
    String rootPath, {
    PterodactylTransferPathExclusion? exclude,
    bool allowSymlinks = false,
    String? allowedSymlinkRoot,
    Iterable<String> allowedSymlinkRoots = const <String>[],
  }) async {
    final Directory root = Directory(p.normalize(p.absolute(rootPath)));
    if (!root.existsSync()) {
      throw StateError('Transfer root does not exist: ${root.path}');
    }
    final String canonicalRoot = root.resolveSymbolicLinksSync();
    final List<String> canonicalAllowedRoots = <String>[
      if (allowedSymlinkRoot != null)
        Directory(allowedSymlinkRoot).resolveSymbolicLinksSync(),
      for (final String path in allowedSymlinkRoots)
        Directory(path).resolveSymbolicLinksSync(),
    ];
    final List<_TransferScanFile> pendingFiles = <_TransferScanFile>[];
    final Set<String> directories = <String>{};
    final Set<String> excludedContentDirectories = <String>{};
    _walk(
      physicalDirectory: canonicalRoot,
      logicalDirectory: '',
      sourceRoot: canonicalRoot,
      allowedRoots: canonicalAllowedRoots,
      allowSymlinks: allowSymlinks,
      exclude: exclude,
      ancestorDirectories: <String>{canonicalRoot},
      files: pendingFiles,
      directories: directories,
      excludedContentDirectories: excludedContentDirectories,
    );
    // Validate traversal first, then overlap independent reads without changing
    // directory traversal order or the surrounding transfer transaction.
    final List<PterodactylTransferFileEntry> entries = await boundedMap(
      pendingFiles,
      (_TransferScanFile pending) async {
        final File file = File(pending.sourcePath);
        return PterodactylTransferFileEntry(
          path: pending.relativePath,
          sourcePath: file.path,
          size: file.lengthSync(),
          sha256: await _hashFile(file),
        );
      },
    );
    return PterodactylTransferFileManifest(
      rootPath: root.path,
      files: <String, PterodactylTransferFileEntry>{
        for (final PterodactylTransferFileEntry entry in entries)
          entry.path: entry,
      },
      directories: directories,
      excludedContentDirectories: excludedContentDirectories,
    );
  }

  List<PterodactylTransferChange> diff({
    required PterodactylTransferFileManifest source,
    required PterodactylTransferFileManifest target,
    required PterodactylTransferMode mode,
    PterodactylTransferFileManifest? baseline,
  }) {
    final List<PterodactylTransferChange> changes =
        baseline != null && mode == PterodactylTransferMode.update
        ? _diffSinceBaseline(source: source, target: target, baseline: baseline)
        : _diffEntries(source: source, target: target, mode: mode);
    if (mode != PterodactylTransferMode.update) return changes;
    final List<PterodactylTransferChange> replaced = _replacedJars(
      source: source,
      target: target,
      changes: changes,
    );
    if (replaced.isEmpty) return changes;
    return List<PterodactylTransferChange>.unmodifiable(
      <PterodactylTransferChange>[...changes, ...replaced]
        ..sort(_compareChanges),
    );
  }

  /// Update never deletes Remote files, except an older jar of the same plugin
  /// or mod in plugins/ or mods/: two versions side by side break the server.
  List<PterodactylTransferChange> _replacedJars({
    required PterodactylTransferFileManifest source,
    required PterodactylTransferFileManifest target,
    required List<PterodactylTransferChange> changes,
  }) {
    final Map<String, String?> identities = <String, String?>{};
    String? identity(PterodactylTransferFileEntry entry) =>
        identities.putIfAbsent(
          entry.sourcePath,
          () => _readJarIdentity(entry.sourcePath),
        );
    final Map<String, PterodactylTransferChange> deletions =
        <String, PterodactylTransferChange>{};
    for (final PterodactylTransferChange change in changes) {
      if (change.kind != PterodactylTransferChangeKind.add ||
          change.entryKind != PterodactylTransferEntryKind.file ||
          !_isManagedJar(change.path)) {
        continue;
      }
      final String directory = p.posix.dirname(change.path);
      final List<String> remoteJars =
          target.files.keys
              .where(
                (String path) =>
                    p.posix.dirname(path) == directory &&
                    _isManagedJar(path) &&
                    !source.files.containsKey(path) &&
                    !deletions.containsKey(path),
              )
              .toList(growable: false)
            ..sort();
      // Unzipping the pushed jar is only worth it with a candidate to match.
      if (remoteJars.isEmpty) continue;
      final String? pushedIdentity = identity(source.files[change.path]!);
      final String pushedStem = _jarNameStem(p.posix.basename(change.path));
      for (final String remotePath in remoteJars) {
        final PterodactylTransferFileEntry remoteEntry =
            target.files[remotePath]!;
        final String? remoteIdentity = identity(remoteEntry);
        final bool samePlugin = pushedIdentity != null && remoteIdentity != null
            ? pushedIdentity == remoteIdentity
            : pushedStem.isNotEmpty &&
                  pushedStem == _jarNameStem(p.posix.basename(remotePath));
        if (!samePlugin) continue;
        deletions[remotePath] = PterodactylTransferChange(
          path: remotePath,
          kind: PterodactylTransferChangeKind.delete,
          targetSize: remoteEntry.size,
          replacedBy: change.path,
        );
      }
    }
    return deletions.values.toList(growable: false);
  }

  static bool _isManagedJar(String path) {
    final String directory = p.posix.dirname(path);
    return (directory == 'plugins' || directory == 'mods') &&
        path.toLowerCase().endsWith('.jar');
  }

  List<PterodactylTransferChange> _diffEntries({
    required PterodactylTransferFileManifest source,
    required PterodactylTransferFileManifest target,
    required PterodactylTransferMode mode,
  }) {
    for (final String path in source.files.keys) {
      if (target.directories.contains(path)) {
        throw StateError(
          'Transfer cannot replace target directory with file: $path',
        );
      }
    }
    for (final String path in source.transferableDirectories) {
      if (target.files.containsKey(path)) {
        throw StateError(
          'Transfer cannot replace target file with directory: $path',
        );
      }
    }
    final List<PterodactylTransferChange> changes =
        <PterodactylTransferChange>[];
    final List<String> sourcePaths = source.files.keys.toList()..sort();
    for (final String path in sourcePaths) {
      final PterodactylTransferFileEntry sourceEntry = source.files[path]!;
      final PterodactylTransferFileEntry? targetEntry = target.files[path];
      if (targetEntry == null) {
        changes.add(
          PterodactylTransferChange(
            path: path,
            kind: PterodactylTransferChangeKind.add,
            sourceSize: sourceEntry.size,
          ),
        );
      } else if (targetEntry.sha256 != sourceEntry.sha256) {
        changes.add(
          PterodactylTransferChange(
            path: path,
            kind: PterodactylTransferChangeKind.update,
            sourceSize: sourceEntry.size,
            targetSize: targetEntry.size,
          ),
        );
      }
    }
    final List<String> sourceDirectories = source.directories.toList()..sort();
    for (final String path in sourceDirectories) {
      if (!source.excludedContentDirectories.contains(path) &&
          !target.directories.contains(path) &&
          !_hasFileDescendant(source, path)) {
        changes.add(
          PterodactylTransferChange(
            path: path,
            kind: PterodactylTransferChangeKind.add,
            entryKind: PterodactylTransferEntryKind.directory,
          ),
        );
      }
    }
    if (mode == PterodactylTransferMode.mirror) {
      final List<String> targetPaths = target.files.keys.toList()..sort();
      for (final String path in targetPaths) {
        if (!source.files.containsKey(path)) {
          changes.add(
            PterodactylTransferChange(
              path: path,
              kind: PterodactylTransferChangeKind.delete,
              targetSize: target.files[path]!.size,
            ),
          );
        }
      }
      final List<String> targetDirectories = target.directories.toList()
        ..sort();
      for (final String path in targetDirectories) {
        if (!source.directories.contains(path) &&
            !target.excludedContentDirectories.contains(path)) {
          changes.add(
            PterodactylTransferChange(
              path: path,
              kind: PterodactylTransferChangeKind.delete,
              entryKind: PterodactylTransferEntryKind.directory,
            ),
          );
        }
      }
    }
    changes.sort(_compareChanges);
    return List<PterodactylTransferChange>.unmodifiable(changes);
  }

  List<PterodactylTransferChange> _diffSinceBaseline({
    required PterodactylTransferFileManifest source,
    required PterodactylTransferFileManifest target,
    required PterodactylTransferFileManifest baseline,
  }) {
    final Set<String> sourceDirectories = source.transferableDirectories;
    final Set<String> targetDirectories = target.transferableDirectories;
    final Set<String> baselineDirectories = baseline.transferableDirectories;
    final Set<String> conflicts = <String>{};
    final List<PterodactylTransferChange> candidates =
        <PterodactylTransferChange>[];
    final Set<String> sourcePaths = <String>{
      ...source.files.keys,
      ...source.transferableDirectories,
    };
    for (final String path in sourcePaths) {
      final String? local = _entryIdentity(source, path, sourceDirectories);
      final String? previous = _entryIdentity(
        baseline,
        path,
        baselineDirectories,
      );
      final String? remote = _entryIdentity(target, path, targetDirectories);
      if (local == previous || local == remote) continue;
      if (remote != previous) {
        conflicts.add(path);
        continue;
      }
      // A changed child must not silently resurrect a directory removed or
      // replaced remotely since the common snapshot.
      String ancestor = p.posix.dirname(path);
      while (ancestor != '.') {
        final String? before = _entryIdentity(
          baseline,
          ancestor,
          baselineDirectories,
        );
        if (before == 'directory' &&
            _entryIdentity(target, ancestor, targetDirectories) != before) {
          conflicts.add(ancestor);
        }
        ancestor = p.posix.dirname(ancestor);
      }
      candidates.add(
        PterodactylTransferChange(
          path: path,
          kind: remote == null
              ? PterodactylTransferChangeKind.add
              : PterodactylTransferChangeKind.update,
          entryKind: source.files.containsKey(path)
              ? PterodactylTransferEntryKind.file
              : PterodactylTransferEntryKind.directory,
        ),
      );
    }
    if (conflicts.isNotEmpty) throw PterodactylTransferConflict(conflicts);
    return _diffEntries(
      source: selectSource(source: source, changes: candidates),
      target: target,
      mode: PterodactylTransferMode.update,
    );
  }

  String? _entryIdentity(
    PterodactylTransferFileManifest manifest,
    String path,
    Set<String> directories,
  ) {
    final PterodactylTransferFileEntry? file = manifest.files[path];
    if (file != null) return 'file:${file.sha256}';
    return directories.contains(path) ? 'directory' : null;
  }

  /// The exact source tree required by a preview, without unchanged files.
  PterodactylTransferFileManifest selectSource({
    required PterodactylTransferFileManifest source,
    required List<PterodactylTransferChange> changes,
  }) {
    final Map<String, PterodactylTransferFileEntry> files =
        <String, PterodactylTransferFileEntry>{};
    final Set<String> directories = <String>{};
    for (final PterodactylTransferChange change in changes) {
      if (change.kind == PterodactylTransferChangeKind.delete) continue;
      _validatedParts(change.path);
      if (change.entryKind == PterodactylTransferEntryKind.file) {
        final PterodactylTransferFileEntry? file = source.files[change.path];
        if (file == null) {
          throw StateError('Transfer source file is missing: ${change.path}');
        }
        files[change.path] = file;
      } else {
        if (!source.transferableDirectories.contains(change.path)) {
          throw StateError(
            'Transfer source directory is missing: ${change.path}',
          );
        }
        directories.add(change.path);
      }
      String ancestor = p.posix.dirname(change.path);
      while (ancestor != '.') {
        directories.add(ancestor);
        ancestor = p.posix.dirname(ancestor);
      }
    }
    return PterodactylTransferFileManifest(
      rootPath: source.rootPath,
      files: files,
      directories: directories,
      excludedContentDirectories: const <String>{},
    );
  }

  /// Only committed entries advance the common snapshot. Remote drift and
  /// Local deletions keep their previous base for a later conflict check.
  PterodactylTransferFileManifest advanceBaseline({
    required PterodactylTransferFileManifest baseline,
    required PterodactylTransferFileManifest source,
    required List<PterodactylTransferChange> changes,
    PterodactylTransferFileManifest? target,
  }) {
    final PterodactylTransferFileManifest selected = selectSource(
      source: source,
      changes: changes,
    );
    final Map<String, PterodactylTransferFileEntry> commonFiles =
        <String, PterodactylTransferFileEntry>{
          ...selected.files,
          if (target != null)
            for (final MapEntry<String, PterodactylTransferFileEntry> file
                in source.files.entries)
              if (target.files[file.key]?.sha256 == file.value.sha256)
                file.key: file.value,
        };
    final Set<String> commonDirectories = <String>{
      ...selected.directories,
      if (target != null)
        ...source.transferableDirectories.intersection(
          target.transferableDirectories,
        ),
    };
    final Map<String, PterodactylTransferFileEntry> files =
        Map<String, PterodactylTransferFileEntry>.from(baseline.files);
    final Set<String> directories = Set<String>.from(
      baseline.transferableDirectories,
    );
    if (target != null) {
      final Set<String> sourceDirectories = source.transferableDirectories;
      final Set<String> targetDirectories = target.transferableDirectories;
      bool absentOnBoth(String path) =>
          _entryIdentity(source, path, sourceDirectories) == null &&
          _entryIdentity(target, path, targetDirectories) == null;
      files.removeWhere(
        (String path, PterodactylTransferFileEntry _) => absentOnBoth(path),
      );
      directories.removeWhere(absentOnBoth);
    }
    for (final String directory in commonDirectories) {
      files.remove(directory);
      directories.add(directory);
    }
    for (final MapEntry<String, PterodactylTransferFileEntry> file
        in commonFiles.entries) {
      files.removeWhere(
        (String path, PterodactylTransferFileEntry _) =>
            path.startsWith('${file.key}/'),
      );
      directories.removeWhere(
        (String path) => path == file.key || path.startsWith('${file.key}/'),
      );
      files[file.key] = file.value;
    }
    return PterodactylTransferFileManifest(
      rootPath: source.rootPath,
      files: files,
      directories: directories,
      excludedContentDirectories: const <String>{},
    );
  }

  Future<void> apply({
    required PterodactylTransferFileManifest source,
    required String targetRootPath,
    required List<PterodactylTransferChange> changes,
    required String operationId,
    bool replaceDestinationLinks = false,
  }) async {
    final String targetRoot = p.normalize(p.absolute(targetRootPath));
    _validateComponent(operationId);
    _requireDirectoryRoot(targetRoot);
    final List<PterodactylTransferChange> directoryAdds =
        changes
            .where(
              (PterodactylTransferChange change) =>
                  change.entryKind == PterodactylTransferEntryKind.directory &&
                  change.kind == PterodactylTransferChangeKind.add,
            )
            .toList(growable: false)
          ..sort(_compareShallowestFirst);
    for (final PterodactylTransferChange change in directoryAdds) {
      _ensureSafeDirectory(
        targetRoot,
        change.path,
        replaceLinks: replaceDestinationLinks,
      );
    }

    for (final PterodactylTransferChange change in changes) {
      if (change.entryKind == PterodactylTransferEntryKind.directory ||
          change.kind == PterodactylTransferChangeKind.delete) {
        continue;
      }
      final PterodactylTransferFileEntry sourceEntry =
          source.files[change.path]!;
      final String destination = _safeDestination(targetRoot, change.path);
      _ensureSafeDirectory(
        targetRoot,
        p.posix.dirname(change.path),
        replaceLinks: replaceDestinationLinks,
      );
      final FileSystemEntityType existing = FileSystemEntity.typeSync(
        destination,
        followLinks: false,
      );
      if (existing == FileSystemEntityType.directory ||
          existing == FileSystemEntityType.link && !replaceDestinationLinks) {
        throw StateError(
          'Refusing to replace a non-file transfer target: ${change.path}',
        );
      }
      final String temporary = p.join(
        p.dirname(destination),
        '.${p.basename(destination)}.multiplexor-$operationId.part',
      );
      final File temporaryFile = File(temporary);
      if (FileSystemEntity.typeSync(temporary, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw StateError('Transfer staging path already exists: $temporary');
      }
      try {
        await File(sourceEntry.sourcePath).copy(temporary);
        final String copiedHash = await _hashFile(temporaryFile);
        if (copiedHash != sourceEntry.sha256) {
          throw StateError(
            'Staged transfer verification failed: ${change.path}',
          );
        }
        _replaceStagedFile(
          staged: temporaryFile,
          destination: destination,
          operationId: operationId,
        );
      } finally {
        if (temporaryFile.existsSync()) temporaryFile.deleteSync();
      }
    }

    final List<PterodactylTransferChange> deletions =
        changes
            .where(
              (PterodactylTransferChange change) =>
                  change.kind == PterodactylTransferChangeKind.delete,
            )
            .toList(growable: false)
          ..sort(
            (PterodactylTransferChange left, PterodactylTransferChange right) =>
                right.path.compareTo(left.path),
          );
    for (final PterodactylTransferChange change in deletions) {
      if (change.entryKind != PterodactylTransferEntryKind.file) continue;
      final String destination = _safeDestination(targetRoot, change.path);
      _requireSafeParents(targetRoot, change.path);
      final FileSystemEntityType type = FileSystemEntity.typeSync(
        destination,
        followLinks: false,
      );
      if (type == FileSystemEntityType.file) {
        File(destination).deleteSync();
      } else if (type != FileSystemEntityType.notFound) {
        throw StateError(
          'Refusing to delete a non-file transfer target: ${change.path}',
        );
      }
    }
    final List<PterodactylTransferChange> directoryDeletions =
        changes
            .where(
              (PterodactylTransferChange change) =>
                  change.entryKind == PterodactylTransferEntryKind.directory &&
                  change.kind == PterodactylTransferChangeKind.delete,
            )
            .toList(growable: false)
          ..sort(_compareDeepestFirst);
    for (final PterodactylTransferChange change in directoryDeletions) {
      final String destination = _safeDestination(targetRoot, change.path);
      _requireSafeParents(targetRoot, change.path);
      final FileSystemEntityType type = FileSystemEntity.typeSync(
        destination,
        followLinks: false,
      );
      if (type == FileSystemEntityType.directory) {
        Directory(destination).deleteSync();
      } else if (type != FileSystemEntityType.notFound) {
        throw StateError(
          'Refusing to delete a non-directory transfer target: '
          '${change.path}',
        );
      }
    }
  }

  bool _hasFileDescendant(
    PterodactylTransferFileManifest manifest,
    String directory,
  ) {
    final String prefix = '$directory/';
    return manifest.files.keys.any((String path) => path.startsWith(prefix));
  }

  int _compareChanges(
    PterodactylTransferChange left,
    PterodactylTransferChange right,
  ) {
    final int pathOrder = left.path.compareTo(right.path);
    if (pathOrder != 0) return pathOrder;
    final int entryOrder = left.entryKind.index.compareTo(
      right.entryKind.index,
    );
    return entryOrder != 0
        ? entryOrder
        : left.kind.index.compareTo(right.kind.index);
  }

  int _compareShallowestFirst(
    PterodactylTransferChange left,
    PterodactylTransferChange right,
  ) {
    final int depth = p.posix
        .split(left.path)
        .length
        .compareTo(p.posix.split(right.path).length);
    return depth != 0 ? depth : left.path.compareTo(right.path);
  }

  int _compareDeepestFirst(
    PterodactylTransferChange left,
    PterodactylTransferChange right,
  ) => -_compareShallowestFirst(left, right);

  Future<void> replaceWithBackup({
    required String backupRootPath,
    required String targetRootPath,
    required String operationId,
  }) async {
    final PterodactylTransferFileManifest backup = await scan(
      backupRootPath,
      allowSymlinks: false,
    );
    final PterodactylTransferFileManifest current = await scan(
      targetRootPath,
      allowSymlinks: false,
    );
    final List<PterodactylTransferChange> changes = diff(
      source: backup,
      target: current,
      mode: PterodactylTransferMode.mirror,
    );
    await apply(
      source: backup,
      targetRootPath: targetRootPath,
      changes: changes,
      operationId: operationId,
    );
  }

  Future<String> _hashFile(File file) async {
    if (_fileHasher != null) return _fileHasher(file);
    final Digest digest = await sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  bool _walk({
    required String physicalDirectory,
    required String logicalDirectory,
    required String sourceRoot,
    required List<String> allowedRoots,
    required bool allowSymlinks,
    required PterodactylTransferPathExclusion? exclude,
    required Set<String> ancestorDirectories,
    required List<_TransferScanFile> files,
    required Set<String> directories,
    required Set<String> excludedContentDirectories,
  }) {
    bool containsExcludedContent = false;
    final List<FileSystemEntity> entities =
        Directory(physicalDirectory).listSync(followLinks: false)..sort(
          (FileSystemEntity left, FileSystemEntity right) =>
              p.basename(left.path).compareTo(p.basename(right.path)),
        );
    for (final FileSystemEntity entity in entities) {
      final String name = p.basename(entity.path);
      _validateComponent(name);
      final String relative = logicalDirectory.isEmpty
          ? name
          : p.posix.join(logicalDirectory, name);
      if (exclude?.call(relative) ?? false) {
        containsExcludedContent = true;
        continue;
      }
      final FileSystemEntityType directType = FileSystemEntity.typeSync(
        entity.path,
        followLinks: false,
      );
      String physicalPath = entity.path;
      FileSystemEntityType effectiveType = directType;
      if (directType == FileSystemEntityType.link) {
        if (!allowSymlinks) {
          throw StateError('Transfer source contains a symlink: $relative');
        }
        physicalPath = entity.resolveSymbolicLinksSync();
        if (!_insideOrEqual(sourceRoot, physicalPath) &&
            !allowedRoots.any(
              (String root) => _insideOrEqual(root, physicalPath),
            )) {
          throw StateError(
            'Transfer symlink escapes its allowed root: $relative',
          );
        }
        effectiveType = FileSystemEntity.typeSync(physicalPath);
      }
      if (effectiveType == FileSystemEntityType.directory) {
        final String canonical = Directory(
          physicalPath,
        ).resolveSymbolicLinksSync();
        if (ancestorDirectories.contains(canonical)) {
          throw StateError(
            'Transfer symlink creates a directory cycle: $relative',
          );
        }
        directories.add(relative);
        final bool childContainsExcludedContent = _walk(
          physicalDirectory: canonical,
          logicalDirectory: relative,
          sourceRoot: sourceRoot,
          allowedRoots: allowedRoots,
          allowSymlinks: allowSymlinks,
          exclude: exclude,
          ancestorDirectories: <String>{...ancestorDirectories, canonical},
          files: files,
          directories: directories,
          excludedContentDirectories: excludedContentDirectories,
        );
        if (childContainsExcludedContent) {
          excludedContentDirectories.add(relative);
          containsExcludedContent = true;
        }
      } else if (effectiveType == FileSystemEntityType.file) {
        files.add((relativePath: relative, sourcePath: physicalPath));
      } else {
        throw StateError('Unsupported transfer entry: $relative');
      }
    }
    return containsExcludedContent;
  }

  void _requireDirectoryRoot(String path) {
    final FileSystemEntityType type = FileSystemEntity.typeSync(
      path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.directory) {
      throw StateError('Transfer destination is not a real directory: $path');
    }
  }

  void _ensureSafeDirectory(
    String root,
    String relative, {
    bool replaceLinks = false,
  }) {
    if (relative == '.' || relative.isEmpty) return;
    final List<String> parts = _validatedParts(relative);
    String current = root;
    for (final String part in parts) {
      current = p.join(current, part);
      final FileSystemEntityType type = FileSystemEntity.typeSync(
        current,
        followLinks: false,
      );
      if (type == FileSystemEntityType.notFound) {
        Directory(current).createSync();
      } else if (type == FileSystemEntityType.link && replaceLinks) {
        Link(current).deleteSync();
        Directory(current).createSync();
      } else if (type != FileSystemEntityType.directory) {
        throw StateError(
          'Transfer destination path is not a directory: $relative',
        );
      }
    }
  }

  void _requireSafeParents(String root, String relative) {
    final List<String> parts = _validatedParts(relative);
    String parent = root;
    for (final String part in parts.take(parts.length - 1)) {
      parent = p.join(parent, part);
      final FileSystemEntityType type = FileSystemEntity.typeSync(
        parent,
        followLinks: false,
      );
      if (type == FileSystemEntityType.notFound) return;
      if (type != FileSystemEntityType.directory) {
        throw StateError(
          'Transfer deletion parent is not a real directory: $relative',
        );
      }
    }
  }

  String _safeDestination(String root, String relative) {
    final List<String> parts = _validatedParts(relative);
    final String destination = p.normalize(p.joinAll(<String>[root, ...parts]));
    if (!p.isWithin(root, destination)) {
      throw StateError('Transfer path escaped its destination: $relative');
    }
    return destination;
  }

  List<String> _validatedParts(String relative) {
    if (relative.isEmpty ||
        p.posix.isAbsolute(relative) ||
        p.windows.isAbsolute(relative)) {
      throw StateError('Invalid transfer path: $relative');
    }
    final List<String> parts = p.posix.split(relative);
    for (final String part in parts) {
      _validateComponent(part);
    }
    return parts;
  }

  void _validateComponent(String value) {
    if (value.isEmpty ||
        value == '.' ||
        value == '..' ||
        value.contains('/') ||
        value.contains('\\') ||
        value.contains('\u0000')) {
      throw StateError('Unsafe transfer path component.');
    }
  }

  bool _insideOrEqual(String root, String candidate) =>
      p.equals(root, candidate) || p.isWithin(root, candidate);

  void _replaceStagedFile({
    required File staged,
    required String destination,
    required String operationId,
  }) {
    final FileSystemEntityType existing = FileSystemEntity.typeSync(
      destination,
      followLinks: false,
    );
    final String previousPath =
        '$destination.multiplexor-$operationId.previous';
    if (FileSystemEntity.typeSync(previousPath, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw StateError('Transfer recovery path already exists.');
    }
    bool movedPrevious = false;
    bool installedNew = false;
    try {
      if (existing == FileSystemEntityType.file) {
        File(destination).renameSync(previousPath);
        movedPrevious = true;
      } else if (existing == FileSystemEntityType.link) {
        Link(destination).renameSync(previousPath);
        movedPrevious = true;
      }
      staged.renameSync(destination);
      installedNew = true;
      if (movedPrevious) _deleteFileOrLink(previousPath);
    } catch (_) {
      final FileSystemEntityType installed = FileSystemEntity.typeSync(
        destination,
        followLinks: false,
      );
      if (installedNew &&
          (installed == FileSystemEntityType.file ||
              installed == FileSystemEntityType.link)) {
        _deleteFileOrLink(destination);
      }
      if (movedPrevious &&
          FileSystemEntity.typeSync(previousPath, followLinks: false) !=
              FileSystemEntityType.notFound) {
        if (FileSystemEntity.typeSync(previousPath, followLinks: false) ==
            FileSystemEntityType.link) {
          Link(previousPath).renameSync(destination);
        } else {
          File(previousPath).renameSync(destination);
        }
      }
      rethrow;
    }
  }

  void _deleteFileOrLink(String path) {
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.link) {
      Link(path).deleteSync();
    } else {
      File(path).deleteSync();
    }
  }
}

final class PterodactylTransferConflict implements Exception {
  PterodactylTransferConflict(Iterable<String> conflictingPaths)
    : paths = List<String>.unmodifiable(conflictingPaths.toList()..sort());

  final List<String> paths;

  @override
  String toString() =>
      'Local and Remote both changed since the last shared snapshot: ${paths.join(', ')}. Resolve these files before pushing.';
}

const int _jarMetadataLimit = 1024 * 1024;

/// The plugin or mod id declared inside a jar, lowercased, or null when the
/// jar is unreadable or declares none.
String? _readJarIdentity(String path) {
  if (path.isEmpty) return null;
  InputFileStream? input;
  try {
    input = InputFileStream(path);
    final Archive archive = ZipDecoder().decodeStream(input);
    String? read(String name) {
      final ArchiveFile? entry = archive.findFile(name);
      if (entry == null || !entry.isFile || entry.size > _jarMetadataLimit) {
        return null;
      }
      final List<int>? bytes = entry.readBytes();
      return bytes == null ? null : utf8.decode(bytes, allowMalformed: true);
    }

    for (final String name in const <String>[
      'plugin.yml',
      'paper-plugin.yml',
    ]) {
      final String? text = read(name);
      if (text == null) continue;
      final Object? yaml = loadYaml(text);
      final Object? id = yaml is YamlMap ? yaml['name'] : null;
      if (id is String && id.trim().isNotEmpty) return id.trim().toLowerCase();
    }
    final String? fabric = read('fabric.mod.json');
    if (fabric != null) {
      final Object? json = jsonDecode(fabric);
      final Object? id = json is Map<String, Object?> ? json['id'] : null;
      if (id is String && id.trim().isNotEmpty) return id.trim().toLowerCase();
    }
    for (final String name in const <String>[
      'META-INF/neoforge.mods.toml',
      'META-INF/mods.toml',
    ]) {
      final String? text = read(name);
      if (text == null) continue;
      final RegExpMatch? match = RegExp(
        r"""^\s*modId\s*=\s*["']([^"']+)["']""",
        multiLine: true,
      ).firstMatch(text);
      if (match != null) return match.group(1)!.trim().toLowerCase();
    }
    return null;
  } on Object {
    // A corrupt or non-zip jar falls back to its file name.
    return null;
  } finally {
    input?.closeSync();
  }
}

/// A jar's file name without its version: `Foo-Bukkit-1.2.jar` and
/// `Foo-Bukkit_v2.jar` are both `foo-bukkit`.
String _jarNameStem(String fileName) {
  final String name = fileName.toLowerCase().endsWith('.jar')
      ? fileName.substring(0, fileName.length - 4)
      : fileName;
  final RegExpMatch? versioned = RegExp(
    r'^(.*?)[-_ +]v?\d',
    caseSensitive: false,
  ).firstMatch(name);
  return (versioned?.group(1) ?? name).trim().toLowerCase();
}
