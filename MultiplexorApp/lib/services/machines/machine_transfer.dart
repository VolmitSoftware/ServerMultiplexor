import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import '../native_command_service.dart';
import 'copy_manifest.dart';
import 'machine.dart';
import 'machine_connection.dart';
import 'machine_links.dart';
import 'server_copy_ends.dart';
import 'server_id.dart';

const int copyChunk = 256 * 1024;

/// Pieces under way at once. Together they fill a fast line with a long way.
const int copyWindow = 64;

final class CopyProgress {
  const CopyProgress(this.sent, this.total);

  final int sent;
  final int total;

  double get fraction => total == 0 ? 1 : sent / total;
}

/// The owner ended a copy. What arrived stays for the next one.
final class CopyStopped implements Exception {
  const CopyStopped();
}

/// Copies one server between this computer and its machines. Files between two
/// machines pass through here.
final class ServerCopier {
  ServerCopier(
    this._links,
    this._commands, {
    this.retries = const <Duration>[
      Duration(seconds: 2),
      Duration(seconds: 5),
      Duration(seconds: 10),
      Duration(seconds: 20),
      Duration(seconds: 40),
    ],
  });

  final MachineLinks _links;
  final NativeCommandService _commands;

  /// How long to wait after each lost connection without progress in between.
  final List<Duration> retries;

  final Completer<Never> _stopped = Completer<Never>();
  final List<MachineConnection> _connections = <MachineConnection>[];
  bool _installing = false;

  /// Makes [copy] fail with [CopyStopped], unless the server is there already.
  void stop() {
    if (_installing || _stopped.isCompleted) return;
    _stopped.completeError(const CopyStopped());
    unawaited(_hangUp());
  }

  Future<void> _hangUp() => Future.wait(<Future<void>>[
    for (final MachineConnection connection in _connections) connection.close(),
  ]);

  /// [step], or [CopyStopped] as soon as the owner ends the copy.
  Future<T> _unlessStopped<T>(Future<T> step) =>
      Future.any(<Future<T>>[_stopped.future, step]);

  /// The same for a step of [target]. One that writes to this computer has to
  /// end first, or it would meddle with the next copy to the same name.
  Future<T> _at<T>(CopyTarget target, Future<T> step) =>
      target is LocalCopyTarget ? step : _unlessStopped(step);

  /// Copies the stopped server [from] to the machine [to], where [localMachine]
  /// is this computer.
  Future<CopiedServer> copy(
    ServerId from, {
    required String to,
    String? name,
    void Function(CopyProgress progress)? onProgress,
  }) async {
    final Machine? sourceMachine = from.machine == null
        ? null
        : _links.store.require(from.machine!);
    final Machine? targetMachine = to == localMachine
        ? null
        : _links.store.require(to);
    if (sourceMachine?.id == targetMachine?.id) {
      throw FormatException(
        '${from.name} is already on ${targetMachine?.name ?? thisMachineName}. '
        'Copy it there with instance clone.',
      );
    }
    MachineConnection connect(Machine machine) {
      final MachineConnection connection = _links.separate(machine);
      _connections.add(connection);
      return connection;
    }

    final CopySource source = sourceMachine == null
        ? LocalCopySource(_commands, from.profile, from.name)
        : MachineCopySource(connect(sourceMachine), from.profile, from.name);
    final CopyTarget target = targetMachine == null
        ? LocalCopyTarget(_commands, from.profile, name ?? from.name)
        : MachineCopyTarget(
            connect(targetMachine),
            from.profile,
            name ?? from.name,
          );
    _stopped.future.ignore();
    try {
      return await _run(source, target, onProgress);
    } catch (_) {
      if (_stopped.isCompleted) throw const CopyStopped();
      rethrow;
    } finally {
      try {
        await target.close();
      } finally {
        await _hangUp();
      }
    }
  }

  Future<CopiedServer> _run(
    CopySource source,
    CopyTarget target,
    void Function(CopyProgress progress)? onProgress,
  ) async {
    await _at(target, target.check());
    final CopyManifest manifest = await _unlessStopped(source.describe());
    final int total = manifest.size;
    int failures = 0;
    int left = manifest.files.length;
    while (true) {
      try {
        final Set<String> missing = (await _at(
          target,
          target.begin(manifest),
        )).toSet();
        final List<CopyFile> files = <CopyFile>[
          for (final CopyFile file in manifest.files)
            if (missing.contains(file.path)) file,
        ];
        if (files.length < left) failures = 0;
        left = files.length;
        int sent =
            total - files.fold(0, (int sum, CopyFile file) => sum + file.size);
        void report() => onProgress?.call(CopyProgress(sent, total));
        report();
        await _transfer(source, target, files, (int bytes) {
          sent += bytes;
          report();
        });
        _installing = !_stopped.isCompleted;
        if (!_installing) throw const CopyStopped();
        return await target.finish();
      } on MachineOffline {
        _installing = false;
        if (_stopped.isCompleted) throw const CopyStopped();
        if (failures == retries.length) {
          final String lost = _connections
              .firstWhere(
                (MachineConnection it) => it.state != MachineState.online,
                orElse: () => _connections.last,
              )
              .machine
              .name;
          throw MachineOffline(
            'Lost the connection to $lost. Copy ${manifest.server} again to '
            'continue where it stopped.',
          );
        }
        await _unlessStopped(Future<void>.delayed(retries[failures++]));
        for (final MachineConnection connection in _connections) {
          connection.retryNow();
        }
      }
    }
  }

  /// Sends [files] piece by piece, [copyWindow] at a time. The pieces of one
  /// file are written in order.
  Future<void> _transfer(
    CopySource source,
    CopyTarget target,
    List<CopyFile> files,
    void Function(int bytes) onSent,
  ) async {
    int active = 0;
    Completer<void>? room;
    (Object, StackTrace)? failure;

    Future<void> send(
      CopyFile file,
      int offset,
      int count,
      Future<void> turn,
      Completer<void> written,
    ) async {
      active++;
      try {
        final Uint8List bytes = await _unlessStopped(
          source.read(file.path, offset, count),
        );
        if (bytes.length != count) {
          throw StateError('${file.path} changed while it was copied.');
        }
        await turn;
        if (failure != null) return;
        final Future<void> write = _at(
          target,
          target.write(file.path, offset, bytes),
        );
        written.complete();
        await write;
        onSent(count);
      } catch (error, stack) {
        failure ??= (error, stack);
      } finally {
        if (!written.isCompleted) written.complete();
        active--;
        room?.complete();
        room = null;
      }
    }

    Future<void> waitForRoom(int limit) async {
      while (active >= limit) {
        await (room ??= Completer<void>()).future;
      }
    }

    for (final CopyFile file in files) {
      Future<void> turn = Future<void>.value();
      for (int offset = 0; offset < file.size; offset += copyChunk) {
        await waitForRoom(copyWindow);
        if (_stopped.isCompleted) {
          failure ??= (const CopyStopped(), StackTrace.empty);
        }
        if (failure != null) break;
        final Completer<void> written = Completer<void>();
        unawaited(
          send(
            file,
            offset,
            math.min(copyChunk, file.size - offset),
            turn,
            written,
          ),
        );
        turn = written.future;
      }
      if (failure != null) break;
    }
    await waitForRoom(1);
    if (failure case (final Object error, final StackTrace stack)) {
      Error.throwWithStackTrace(error, stack);
    }
  }
}
