import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../cli/command_help.dart';
import '../../models/backup_summary.dart';
import '../../models/build_cache.dart';
import '../../models/build_version_catalog.dart';
import '../../models/consumer_profile.dart';
import '../../utils/input_rules.dart';
import '../../utils/process_runner.dart';
import '../consumer_service.dart';
import '../server_commands.dart';
import 'machine_protocol.dart';
import 'machine_uploads.dart';

/// Identifies the exact sources of this executable, so two computers can tell
/// whether they run the same build. Empty when run without `build_exe`.
const String multiplexorBuildId = String.fromEnvironment('MULTIPLEXOR_BUILD');

typedef MachineHandler = Future<MachineFrame> Function(MachineFrame request);

/// Answers the requests of one connected Multiplexor.
final class MachineServer {
  MachineServer({
    required ServerCommands Function(ConsumerProfile) commandsFor,
    required this.consumers,
    Map<String, MachineHandler> handlers = const <String, MachineHandler>{},
  }) : _commandsFor = commandsFor,
       _uploads = MachineUploads(consumers.context.globalStateDir) {
    _handlers = <String, MachineHandler>{
      'capture': _capture,
      'software': _software,
      'versions': _versions,
      'type': _type,
      'dropins': _dropins,
      'backups': _backups,
      'ports': _ports,
      'port': _port,
      'log.stat': _logStat,
      'log.read': _logRead,
      'upload.open': _uploadOpen,
      'upload.write': _uploadWrite,
      'upload.close': _uploadClose,
      ...handlers,
    };
  }

  final ServerCommands Function(ConsumerProfile) _commandsFor;
  final ConsumerService consumers;
  final MachineUploads _uploads;
  late final Map<String, MachineHandler> _handlers;
  final Map<ConsumerProfile, ServerCommands> _commands =
      <ConsumerProfile, ServerCommands>{};

  Map<String, Object?> get greeting => <String, Object?>{
    'protocol': machineProtocol,
    'version': multiplexorVersion,
    'build': multiplexorBuildId,
    'system': Platform.operatingSystem,
    'architecture': architecture,
    'root': consumers.context.rootDir,
  };

  static String get architecture => Abi.current().toString().split('_').last;

  /// Serves until [input] ends, then finishes the commands still running: a
  /// lost connection must not cut a server creation in half.
  Future<void> serve(
    Stream<List<int>> input,
    void Function(Uint8List) output,
  ) async {
    _uploads.prune();
    output(utf8.encode('$machineGreeting${jsonEncode(greeting)}\n'));
    final MachineFrameDecoder decoder = MachineFrameDecoder();
    final Set<Future<void>> running = <Future<void>>{};
    try {
      await for (final List<int> chunk in input) {
        for (final MachineFrame request in decoder.add(chunk)) {
          late final Future<void> answer;
          answer = _answer(request).then((Uint8List reply) {
            running.remove(answer);
            output(reply);
          });
          running.add(answer);
        }
      }
    } finally {
      await Future.wait(running.toList());
      await _uploads.abandon();
      for (final ServerCommands commands in _commands.values) {
        commands.disposeRcon();
      }
    }
  }

  Future<Uint8List> _answer(MachineFrame request) async {
    final int id = request.id;
    Uint8List failure(String message) => encodeMachineFrame(
      MachineFrame(<String, Object?>{'id': id, 'error': message}),
    );
    try {
      final MachineHandler? handler = _handlers[request.head['method']];
      if (handler == null) throw const FormatException('Unknown request');
      final MachineFrame reply = await handler(request);
      return encodeMachineFrame(
        MachineFrame(<String, Object?>{...reply.head, 'id': id}, reply.bytes),
      );
    } on FormatException catch (error) {
      return failure(error.message);
    } on StateError catch (error) {
      return failure(error.message);
    } catch (error) {
      return failure('$error');
    }
  }

  ServerCommands commandsOf(MachineFrame request) {
    final ConsumerProfile profile = profileOf(request);
    return _commands.putIfAbsent(profile, () => _commandsFor(profile));
  }

  static ConsumerProfile profileOf(MachineFrame request) =>
      ConsumerProfile.parse(request.value<String>('profile')) ??
      (throw const FormatException('Unknown platform'));

  static String instanceOf(MachineFrame request) {
    final String name = request.value<String>('instance');
    if (!isValidInstanceName(name)) {
      throw FormatException('Invalid server name: $name');
    }
    return name;
  }

  Future<MachineFrame> _capture(MachineFrame request) async {
    final CapturedResult result = await commandsOf(
      request,
    ).capture(request.strings('args'));
    return MachineFrame(<String, Object?>{
      'code': result.exitCode,
      'out': result.stdout,
      'err': result.stderr,
    });
  }

  Future<MachineFrame> _software(MachineFrame request) async {
    final InstalledServerSoftware? software = await commandsOf(
      request,
    ).installedServerSoftware(profileOf(request), instanceOf(request));
    return MachineFrame(<String, Object?>{
      if (software != null) ...<String, Object?>{
        'type': software.type,
        'name': software.name,
        'version': software.version,
      },
    });
  }

  Future<MachineFrame> _versions(MachineFrame request) async {
    final BuildVersionCatalog catalog = await commandsOf(
      request,
    ).serverVersions(request.value<String>('type'));
    return MachineFrame(<String, Object?>{
      'supported': catalog.supported,
      'latest': catalog.latest,
      'latest_jar': catalog.latestJar,
      'recent': catalog.recentBuilds,
      'cache': <Object?>[
        for (final BuildCacheEntry entry in catalog.cache)
          <String, Object?>{
            'type': entry.type,
            'jar': entry.jarName,
            'age': entry.age.inSeconds,
          },
      ],
    });
  }

  Future<MachineFrame> _type(MachineFrame request) async =>
      MachineFrame(<String, Object?>{
        'type': await commandsOf(request).serverType(instanceOf(request)),
      });

  Future<MachineFrame> _dropins(MachineFrame request) async {
    final DropinFolder folder = await commandsOf(request).dropins();
    return MachineFrame(<String, Object?>{
      'path': folder.path,
      'jars': folder.jars,
    });
  }

  Future<MachineFrame> _backups(MachineFrame request) async =>
      MachineFrame(<String, Object?>{
        'backups': <Object?>[
          for (final BackupSummary backup in await commandsOf(
            request,
          ).listBackups(instanceOf(request)))
            <String, Object?>{
              'id': backup.id,
              'label': backup.label,
              'created': backup.createdAt.toUtc().toIso8601String(),
            },
        ],
      });

  Future<MachineFrame> _ports(MachineFrame request) async =>
      MachineFrame(<String, Object?>{
        'ports': <String, Object?>{
          for (final MapEntry<int, List<String>> entry in (await commandsOf(
            request,
          ).configuredInstancePorts()).entries)
            '${entry.key}': entry.value,
        },
      });

  Future<MachineFrame> _port(MachineFrame request) async =>
      MachineFrame(<String, Object?>{
        'port': await commandsOf(
          request,
        ).availableInstancePort(instanceOf(request)),
      });

  File _log(MachineFrame request) {
    final String root = consumers.rootFor(profileOf(request));
    final String name = instanceOf(request);
    return File(
      request.value<bool>('console')
          ? p.join(root, 'state', 'runtime', '$name.log')
          : p.join(root, 'instances', name, 'logs', 'latest.log'),
    );
  }

  Future<MachineFrame> _logStat(MachineFrame request) async {
    final File log = _log(request);
    if (!log.existsSync()) return MachineFrame(<String, Object?>{});
    final RandomAccessFile file = await log.open();
    try {
      final int length = await file.length();
      return MachineFrame(<String, Object?>{
        'length': length,
      }, await file.read(math.min(request.value<int>('head'), length)));
    } finally {
      await file.close();
    }
  }

  Future<MachineFrame> _logRead(MachineFrame request) async {
    final int count = request.value<int>('count');
    if (count < 0 || count > maxMachineBytes) {
      throw const FormatException('Invalid log size');
    }
    final RandomAccessFile file = await _log(request).open();
    try {
      await file.setPosition(request.value<int>('from'));
      return MachineFrame(<String, Object?>{}, await file.read(count));
    } finally {
      await file.close();
    }
  }

  Future<MachineFrame> _uploadOpen(MachineFrame request) async =>
      MachineFrame(<String, Object?>{
        'upload': await _uploads.open(
          request.value<String>('name'),
          request.value<int>('size'),
        ),
      });

  Future<MachineFrame> _uploadWrite(MachineFrame request) async {
    await _uploads.write(
      request.value<String>('upload'),
      request.value<int>('offset'),
      request.bytes,
    );
    return MachineFrame(<String, Object?>{});
  }

  Future<MachineFrame> _uploadClose(MachineFrame request) async =>
      MachineFrame(<String, Object?>{
        'path': await _uploads.close(
          request.value<String>('upload'),
          request.value<String>('sha256'),
        ),
      });
}
