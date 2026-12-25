import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../models/backup_summary.dart';
import '../../models/build_cache.dart';
import '../../models/build_version_catalog.dart';
import '../../models/consumer_profile.dart';
import '../../utils/process_runner.dart';
import '../server_commands.dart';
import 'machine_connection.dart';
import 'machine_protocol.dart';
import 'machine_ssh.dart';

/// The commands of the workspace on another machine.
final class MachineCommands implements ServerCommands {
  MachineCommands(this.connection, this._ssh, ConsumerProfile profile)
    : _profile = profile,
      _initial = profile;

  final MachineConnection connection;
  final MachineSsh _ssh;
  final ConsumerProfile _initial;
  ConsumerProfile _profile;

  @override
  ConsumerProfile get effectiveConsumer => _profile;

  @override
  void setConsumerOverride(ConsumerProfile? profile) =>
      _profile = profile ?? _initial;

  /// The other side pools its own RCON connections.
  @override
  void disposeRcon() {}

  @override
  Future<int> run(List<String> args) => _ssh.runAttached(
    connection.machine,
    <String>['--consumer', _profile.shortName, ...args],
  );

  @override
  Future<CapturedResult> capture(List<String> args) async {
    try {
      final MachineFrame reply = await _ask('capture', <String, Object?>{
        'args': args,
      });
      return CapturedResult(
        exitCode: reply.value<int>('code'),
        stdout: reply.value<String>('out'),
        stderr: reply.value<String>('err'),
      );
    } on MachineOffline catch (error) {
      return _failed(error.message);
    } on MachineFailure catch (error) {
      return _failed(error.message);
    }
  }

  static CapturedResult _failed(String message) =>
      CapturedResult(exitCode: 255, stdout: '', stderr: message);

  Future<MachineFrame> _ask(
    String method, [
    Map<String, Object?> fields = const <String, Object?>{},
  ]) => connection.request(method, <String, Object?>{
    'profile': _profile.shortName,
    ...fields,
  });

  @override
  Future<InstalledServerSoftware?> installedServerSoftware(
    ConsumerProfile profile,
    String instance,
  ) async {
    final MachineFrame reply = await connection.request(
      'software',
      <String, Object?>{'profile': profile.shortName, 'instance': instance},
    );
    return reply.head.containsKey('type')
        ? (
            type: reply.value<String>('type'),
            name: reply.value<String>('name'),
            version: reply.value<String>('version'),
          )
        : null;
  }

  @override
  Future<BuildVersionCatalog> serverVersions(String type) async {
    final MachineFrame reply = await _ask('versions', <String, Object?>{
      'type': type,
    });
    return BuildVersionCatalog(
      type: type,
      supported: reply.strings('supported'),
      latest: reply.value<String?>('latest'),
      latestJar: reply.value<String?>('latest_jar'),
      recentBuilds: reply.strings('recent'),
      cache: <BuildCacheEntry>[
        for (final Map<String, Object?> entry in _objects(reply, 'cache'))
          BuildCacheEntry(
            type: entry['type']! as String,
            jarName: entry['jar']! as String,
            age: Duration(seconds: entry['age']! as int),
          ),
      ],
    );
  }

  @override
  Future<String?> serverType(String instance) async => (await _ask(
    'type',
    <String, Object?>{'instance': instance},
  )).value<String?>('type');

  @override
  Future<DropinFolder> dropins() async {
    final MachineFrame reply = await _ask('dropins');
    return (path: reply.value<String>('path'), jars: reply.strings('jars'));
  }

  @override
  Future<List<BackupSummary>> listBackups(String instance) async =>
      <BackupSummary>[
        for (final Map<String, Object?> backup in _objects(
          await _ask('backups', <String, Object?>{'instance': instance}),
          'backups',
        ))
          BackupSummary(
            id: backup['id']! as String,
            label: backup['label']! as String,
            createdAt: DateTime.parse(backup['created']! as String),
          ),
      ];

  static List<Map<String, Object?>> _objects(MachineFrame frame, String key) =>
      frame.value<List<Object?>>(key).cast<Map<String, Object?>>();

  @override
  Future<Map<int, List<String>>> configuredInstancePorts() async =>
      <int, List<String>>{
        for (final MapEntry<String, Object?> entry in (await _ask(
          'ports',
        )).value<Map<String, Object?>>('ports').entries)
          int.parse(entry.key): (entry.value! as List<Object?>).cast<String>(),
      };

  @override
  Future<int> availableInstancePort(String instance) async => (await _ask(
    'port',
    <String, Object?>{'instance': instance},
  )).value<int>('port');

  @override
  Future<String> place(String localPath) =>
      uploadToMachine(connection, File(localPath));
}

const int _uploadChunk = 256 * 1024;

/// Kept small so an upload never holds back the live readings that share the
/// connection.
const int _uploadWindow = 4;

/// Sends [file] and returns its path on the other machine.
Future<String> uploadToMachine(
  MachineConnection connection,
  File file, {
  String? name,
}) async {
  final RandomAccessFile source = await file.open();
  late final Digest digest;
  final ByteConversionSink hash = sha256.startChunkedConversion(
    ChunkedConversionSink<Digest>.withCallback(
      (List<Digest> digests) => digest = digests.single,
    ),
  );
  final List<Future<void>> sending = <Future<void>>[];
  try {
    final int size = await source.length();
    final String upload = (await connection.request(
      'upload.open',
      <String, Object?>{'name': name ?? p.basename(file.path), 'size': size},
    )).value<String>('upload');
    for (int offset = 0; offset < size;) {
      final Uint8List bytes = await source.read(
        math.min(_uploadChunk, size - offset),
      );
      if (bytes.isEmpty) throw StateError('${file.path} changed while sending');
      hash.add(bytes);
      if (sending.length >= _uploadWindow) await sending.removeAt(0);
      final Future<void> sent = connection.request(
        'upload.write',
        <String, Object?>{'upload': upload, 'offset': offset},
        bytes,
      );
      // The loop awaits every one, but maybe after another has failed.
      sent.ignore();
      sending.add(sent);
      offset += bytes.length;
    }
    await Future.wait(sending);
    hash.close();
    return (await connection.request('upload.close', <String, Object?>{
      'upload': upload,
      'sha256': '$digest',
    })).value<String>('path');
  } finally {
    await source.close();
  }
}
