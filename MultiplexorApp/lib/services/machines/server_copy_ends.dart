import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../models/consumer_profile.dart';
import '../../utils/async_work_pool.dart';
import '../../utils/delete_path.dart';
import '../../utils/duration_format.dart';
import '../../utils/long_path.dart';
import '../native_command_service.dart';
import '../projects/project_workspace.dart' show projectFreeBytes;
import '../pterodactyl/pterodactyl_transfer_files.dart';
import '../pterodactyl/pterodactyl_transfer_path_policy.dart';
import '../recovery_snapshot.dart';
import 'copy_manifest.dart';
import 'machine_connection.dart';
import 'machine_protocol.dart';
import 'machine_server.dart';

/// The server being copied.
abstract interface class CopySource {
  Future<CopyManifest> describe();

  Future<Uint8List> read(String path, int offset, int count);
}

/// The place the copy goes to.
abstract interface class CopyTarget {
  /// Fails when the name is taken.
  Future<void> check();

  /// Prepares for [manifest] and returns the files that are not there yet.
  Future<List<String>> begin(CopyManifest manifest);

  /// Takes the pieces of each file in order and checks it after the last one.
  Future<void> write(String path, int offset, Uint8List bytes);

  /// Turns the complete files into a server.
  Future<CopiedServer> finish();

  /// Lets go of unfinished files. What is complete stays for the next run.
  Future<void> close();
}

final class LocalCopySource implements CopySource {
  LocalCopySource(this._commands, this._profile, this._name);

  final NativeCommandService _commands;
  final ConsumerProfile _profile;
  final String _name;
  late Directory _folder;

  @override
  Future<CopyManifest> describe() async {
    final ({
      Directory folder,
      Map<String, String> source,
      Map<String, String> settings,
    })
    server = await _commands.copyableServer(_profile, _name);
    _folder = server.folder;
    final (List<CopyFile> files, List<String> directories) = await _scan(
      server.folder.path,
    );
    return CopyManifest(
      id: _randomId(),
      server: _name,
      source: server.source,
      settings: server.settings,
      files: files,
      directories: directories,
    );
  }

  /// Hashing a world takes a while; the dashboard keeps drawing meanwhile.
  static Future<(List<CopyFile>, List<String>)> _scan(String folder) =>
      Isolate.run(() async {
        final PterodactylTransferFileManifest found =
            await const PterodactylTransferFileEngine().scan(
              folder,
              exclude: PterodactylTransferPathPolicy.excludes,
              allowSymlinks: true,
              allowedSymlinkRoots: <String>[p.rootPrefix(folder)],
            );
        return (
          <CopyFile>[
            for (final PterodactylTransferFileEntry file in found.files.values)
              CopyFile(
                path: file.path,
                size: file.size,
                sha256: file.sha256,
                executable:
                    !Platform.isWindows &&
                    File(file.sourcePath).statSync().mode & 0x40 != 0,
              ),
          ],
          found.transferableDirectories.toList()..sort(),
        );
      });

  @override
  Future<Uint8List> read(String path, int offset, int count) =>
      _readPart(_folder, path, offset, count);
}

Future<Uint8List> _readPart(
  Directory folder,
  String path,
  int offset,
  int count,
) async {
  if (!CopyManifest.isSafePath(path) ||
      offset < 0 ||
      count < 0 ||
      count > maxMachineBytes) {
    throw const FormatException('Invalid read');
  }
  final RandomAccessFile file = await File(p.join(folder.path, path)).open();
  try {
    await file.setPosition(offset);
    return await file.read(count);
  } finally {
    await file.close();
  }
}

/// Gathers the files next to the servers and moves them in at the end.
final class LocalCopyTarget implements CopyTarget {
  LocalCopyTarget(this._commands, this._profile, this._name);

  final NativeCommandService _commands;
  final ConsumerProfile _profile;
  final String _name;

  /// Unfinished copies are deleted after this long.
  static const Duration kept = Duration(days: 7);

  /// Marks the copy that writes here now. A session that lost its connection
  /// may linger and must not touch the files of its successor.
  final String _token = _randomId();
  late final Directory _stage = _commands.incomingServer(_profile, _name);
  late final Directory _files = Directory(p.join(_stage.path, 'files'));
  late final Directory _parts = Directory(p.join(_stage.path, 'part-$_token'));
  late final File _owner = File(p.join(_stage.path, 'owner'));

  late CopyManifest _manifest;
  bool _installed = false;
  final Map<String, CopyFile> _missing = <String, CopyFile>{};
  final Map<String, _IncomingFile> _open = <String, _IncomingFile>{};
  int _partCount = 0;

  @override
  Future<void> check() => _commands.checkCopyName(_profile, _name);

  @override
  Future<List<String>> begin(CopyManifest manifest) async {
    await close();
    _manifest = manifest;
    _missing.clear();
    _installed = _commands.isCopyInstalled(_profile, _name, manifest);
    if (_installed) return const <String>[];
    await check();
    final String? problem = manifest.problemOn(Platform.operatingSystem);
    if (problem != null) throw StateError(problem);
    await _prune();
    await _files.create(recursive: true);
    await _owner.writeAsString(_token);
    // A session that lost its connection may have finished until now.
    _installed = _commands.isCopyInstalled(_profile, _name, manifest);
    if (_installed) return const <String>[];
    await for (final FileSystemEntity entry in _stage.list()) {
      if (!p.basename(entry.path).startsWith('part-')) continue;
      // Windows keeps the files of a lingering session until it ends.
      await deletePath(entry.path).catchError((Object _) {});
    }
    await _parts.create();
    final Set<String> arrived = await _keepVerified(_files.path, manifest);
    for (final CopyFile file in manifest.files) {
      if (!arrived.contains(file.path)) _missing[file.path] = file;
    }
    final int needed = _missing.values.fold(
      0,
      (int total, CopyFile file) => total + file.size,
    );
    final int? free = await projectFreeBytes(_files.path);
    if (free != null && free < needed) {
      throw StateError(
        'Not enough disk space: ${formatBytes(needed)} needed, '
        '${formatBytes(free)} free.',
      );
    }
    for (final String path in <String>{
      ...manifest.directories,
      for (final CopyFile file in _missing.values) p.posix.dirname(file.path),
    }) {
      await Directory(p.join(_files.path, path)).create(recursive: true);
    }
    for (final CopyFile file in _missing.values.toList()) {
      if (file.size > 0) continue;
      await File(p.join(_files.path, file.path)).create();
      _missing.remove(file.path);
    }
    return _missing.keys.toList();
  }

  Future<void> _prune() async {
    final Directory all = _stage.parent;
    if (!all.existsSync()) return;
    final DateTime limit = DateTime.now().subtract(kept);
    await for (final FileSystemEntity entry in all.list(followLinks: false)) {
      final FileStat owner = await File(p.join(entry.path, 'owner')).stat();
      final FileStat stat = owner.type == FileSystemEntityType.notFound
          ? await entry.stat()
          : owner;
      if (stat.modified.isBefore(limit)) await deletePath(entry.path);
    }
  }

  /// Deletes everything in [folder] that [manifest] does not hold and returns
  /// the files that match it.
  static Future<Set<String>> _keepVerified(
    String folder,
    CopyManifest manifest,
  ) => Isolate.run(() {
    final Map<String, CopyFile> expected = <String, CopyFile>{
      for (final CopyFile file in manifest.files) file.path: file,
    };
    final Set<String> directories = manifest.directories.toSet();
    final String root = extendedLengthPath(folder);
    final Set<String> arrived = <String>{};
    final List<Directory> stale = <Directory>[];
    for (final FileSystemEntity entity in Directory(
      root,
    ).listSync(recursive: true, followLinks: false)) {
      final String path = p.posix.joinAll(
        p.split(p.relative(entity.path, from: root)),
      );
      final CopyFile? file = expected[path];
      if (entity is Directory) {
        if (!directories.contains(path)) stale.add(entity);
      } else if (entity is File &&
          file != null &&
          entity.lengthSync() == file.size &&
          RecoverySnapshot.fileHash(entity) == file.sha256) {
        arrived.add(path);
      } else {
        entity.deleteSync();
      }
    }
    // Children come after their parents in the listing.
    for (final Directory directory in stale.reversed) {
      if (directory.listSync().isEmpty) directory.deleteSync();
    }
    return arrived;
  });

  @override
  Future<void> write(String path, int offset, Uint8List bytes) {
    final _IncomingFile incoming = _open.putIfAbsent(
      path,
      () => _IncomingFile(
        _missing[path] ?? (throw FormatException('Not expected: $path')),
        File(p.join(_parts.path, '${_partCount++}')),
      ),
    );
    return incoming.gate.run(() async {
      final CopyFile file = incoming.file;
      if (offset != incoming.received ||
          offset + bytes.length > file.size ||
          bytes.isEmpty) {
        throw _changed(path);
      }
      final RandomAccessFile handle = incoming.handle ??= await incoming.part
          .open(mode: FileMode.write);
      await handle.writeFrom(bytes);
      incoming.hash.add(bytes);
      incoming.received += bytes.length;
      if (incoming.received < file.size) return;
      await handle.close();
      incoming.handle = null;
      incoming.hash.close();
      _open.remove(path);
      if ('${incoming.digest}' != file.sha256) throw _changed(path);
      _requireOwned();
      incoming.part.renameSync(p.join(_files.path, path));
      _missing.remove(path);
    });
  }

  static StateError _changed(String path) =>
      StateError('$path changed while it was copied.');

  bool get _owned => _owner.existsSync() && _owner.readAsStringSync() == _token;

  void _requireOwned() {
    if (!_owned) throw StateError('Another copy to $_name has started.');
  }

  @override
  Future<CopiedServer> finish() async {
    if (!_installed) {
      if (_missing.isNotEmpty) {
        throw StateError('${_missing.length} files of $_name are missing.');
      }
      await _markExecutables();
    }
    final CopiedServer copied = await _commands.installCopy(
      _profile,
      _name,
      _manifest,
      _files,
      beforeMove: _requireOwned,
    );
    try {
      await deletePath(_stage.path);
      // Fails while it holds another copy.
      await _stage.parent.delete();
    } on FileSystemException {
      // The server is there. Leftovers go with a later copy, see [kept].
    }
    return copied;
  }

  Future<void> _markExecutables() async {
    if (Platform.isWindows) return;
    final List<String> paths = <String>[
      for (final CopyFile file in _manifest.files)
        if (file.executable) p.join(_files.path, file.path),
    ];
    const int batch = 500;
    for (int start = 0; start < paths.length; start += batch) {
      final ProcessResult marked = await Process.run('chmod', <String>[
        'u+x',
        ...paths.skip(start).take(batch),
      ]);
      if (marked.exitCode != 0) throw StateError('${marked.stderr}'.trim());
    }
  }

  @override
  Future<void> close() async {
    final List<_IncomingFile> open = _open.values.toList();
    _open.clear();
    for (final _IncomingFile incoming in open) {
      await incoming.gate.run(() async => incoming.handle?.close());
    }
    if (_parts.existsSync()) await deletePath(_parts.path);
  }
}

final class _IncomingFile {
  _IncomingFile(this.file, this.part);

  final CopyFile file;
  final File part;
  final AsyncGate gate = AsyncGate();
  RandomAccessFile? handle;
  int received = 0;
  late final Digest digest;
  late final ByteConversionSink hash = sha256.startChunkedConversion(
    ChunkedConversionSink<Digest>.withCallback(
      (List<Digest> digests) => digest = digests.single,
    ),
  );
}

String _randomId() {
  final Random random = Random.secure();
  return <String>[
    for (int index = 0; index < 16; index++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}

/// One end of a copy on another machine; its failures name that machine.
abstract base class _MachineEnd {
  _MachineEnd(this.connection, this.profile);

  final MachineConnection connection;
  final ConsumerProfile profile;

  Future<MachineFrame> ask(
    String method,
    Map<String, Object?> fields, [
    Uint8List? bytes,
  ]) async {
    try {
      return await connection.request('copy.$method', <String, Object?>{
        'profile': profile.shortName,
        ...fields,
      }, bytes);
    } on MachineFailure catch (error) {
      throw MachineFailure('${connection.machine.name}: ${error.message}');
    }
  }
}

final class MachineCopySource extends _MachineEnd implements CopySource {
  MachineCopySource(super.connection, super.profile, this._name);

  final String _name;

  @override
  Future<CopyManifest> describe() async => CopyManifest.fromJson(
    (await ask('describe', <String, Object?>{
      'instance': _name,
    })).value<Map<String, Object?>>('manifest'),
  );

  @override
  Future<Uint8List> read(String path, int offset, int count) async =>
      (await ask('read', <String, Object?>{
        'instance': _name,
        'path': path,
        'offset': offset,
        'count': count,
      })).bytes;
}

final class MachineCopyTarget extends _MachineEnd implements CopyTarget {
  MachineCopyTarget(super.connection, super.profile, this._name);

  final String _name;
  late String _copy;

  @override
  Future<void> check() => ask('check', <String, Object?>{'instance': _name});

  @override
  Future<List<String>> begin(CopyManifest manifest) async {
    final MachineFrame reply = await ask('begin', <String, Object?>{
      'instance': _name,
      'manifest': manifest.toJson(),
    });
    _copy = reply.value<String>('copy');
    return reply.strings('missing');
  }

  @override
  Future<void> write(String path, int offset, Uint8List bytes) => ask(
    'write',
    <String, Object?>{'copy': _copy, 'path': path, 'offset': offset},
    bytes,
  );

  @override
  Future<CopiedServer> finish() async {
    final MachineFrame reply = await ask('finish', <String, Object?>{
      'copy': _copy,
    });
    return (
      name: _name,
      port: reply.value<int>('port'),
      warning: reply.value<String?>('warning'),
    );
  }

  /// The other side lets go when the connection closes.
  @override
  Future<void> close() async {}
}

/// Lets another Multiplexor copy servers from and to this workspace.
Map<String, MachineHandler> serverCopyHandlers(NativeCommandService commands) {
  final Map<String, LocalCopyTarget> targets = <String, LocalCopyTarget>{};
  LocalCopyTarget targetOf(MachineFrame request) =>
      targets[request.value<String>('copy')] ??
      (throw const FormatException('Unknown copy'));
  LocalCopyTarget create(MachineFrame request) => LocalCopyTarget(
    commands,
    MachineServer.profileOf(request),
    MachineServer.instanceOf(request),
  );
  return <String, MachineHandler>{
    'copy.describe': (MachineFrame request) async =>
        MachineFrame(<String, Object?>{
          'manifest': (await LocalCopySource(
            commands,
            MachineServer.profileOf(request),
            MachineServer.instanceOf(request),
          ).describe()).toJson(),
        }),
    'copy.read': (MachineFrame request) async => MachineFrame(
      <String, Object?>{},
      await _readPart(
        commands.serverFolder(
          MachineServer.profileOf(request),
          MachineServer.instanceOf(request),
        ),
        request.value<String>('path'),
        request.value<int>('offset'),
        request.value<int>('count'),
      ),
    ),
    'copy.check': (MachineFrame request) async {
      await create(request).check();
      return MachineFrame(<String, Object?>{});
    },
    'copy.begin': (MachineFrame request) async {
      // A copy whose source dropped out starts over on this connection.
      for (final LocalCopyTarget earlier in targets.values) {
        await earlier.close();
      }
      targets.clear();
      final LocalCopyTarget target = create(request);
      final List<String> missing = await target.begin(
        CopyManifest.fromJson(request.value<Map<String, Object?>>('manifest')),
      );
      final String copy = _randomId();
      targets[copy] = target;
      return MachineFrame(<String, Object?>{'copy': copy, 'missing': missing});
    },
    'copy.write': (MachineFrame request) async {
      await targetOf(request).write(
        request.value<String>('path'),
        request.value<int>('offset'),
        request.bytes,
      );
      return MachineFrame(<String, Object?>{});
    },
    'copy.finish': (MachineFrame request) async {
      final CopiedServer copied = await targetOf(request).finish();
      return MachineFrame(<String, Object?>{
        'port': copied.port,
        'warning': copied.warning,
      });
    },
  };
}
