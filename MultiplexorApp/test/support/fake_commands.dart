import 'dart:async';

import 'package:multiplexor/models/backup_summary.dart';
import 'package:multiplexor/models/build_version_catalog.dart';
import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/server_commands.dart';
import 'package:multiplexor/utils/process_runner.dart';
import 'package:test/fake.dart';

/// Records the commands a flow runs and answers them from a script. A command
/// without an answer succeeds and prints nothing.
final class FakeCommands extends Fake implements ServerCommands {
  final List<String> calls = <String>[];

  /// Commands that wait, and those that have answered.
  final Map<String, Completer<void>> gates = <String, Completer<void>>{};
  final List<String> finished = <String>[];
  final Map<String, CapturedResult> _answers = <String, CapturedResult>{};
  final Map<String, List<BackupSummary>> backups =
      <String, List<BackupSummary>>{};
  final Map<String, InstalledServerSoftware> software =
      <String, InstalledServerSoftware>{};
  Map<int, List<String>> ports = <int, List<String>>{};
  int freePort = 25565;
  final Map<String, String> types = <String, String>{};
  DropinFolder dropinFolder = (path: '/dropins', jars: const <String>[]);

  void answer(String command, String stdout, {int exitCode = 0}) =>
      _answers[command] = CapturedResult(
        exitCode: exitCode,
        stdout: stdout,
        stderr: '',
      );

  void fail(String command, String stderr, {int exitCode = 2}) =>
      _answers[command] = CapturedResult(
        exitCode: exitCode,
        stdout: '',
        stderr: stderr,
      );

  @override
  ConsumerProfile get effectiveConsumer => ConsumerProfile.plugin;

  @override
  void setConsumerOverride(ConsumerProfile? profile) {}

  @override
  void disposeRcon() {}

  @override
  Future<String> place(String localPath) async => localPath;

  @override
  Future<CapturedResult> capture(List<String> args) async {
    final String command = args.join(' ');
    calls.add(command);
    await gates[command]?.future;
    finished.add(command);
    return _answers[command] ??
        CapturedResult(exitCode: 0, stdout: '', stderr: '');
  }

  @override
  Future<int> run(List<String> args) async => (await capture(args)).exitCode;

  @override
  Future<InstalledServerSoftware?> installedServerSoftware(
    ConsumerProfile profile,
    String instance,
  ) async => software[instance];

  @override
  Future<String?> serverType(String instance) async => types[instance];

  @override
  Future<DropinFolder> dropins() async => dropinFolder;

  @override
  Future<List<BackupSummary>> listBackups(String instance) async =>
      backups[instance] ?? const <BackupSummary>[];

  @override
  Future<Map<int, List<String>>> configuredInstancePorts() async => ports;

  @override
  Future<int> availableInstancePort(String instance) async => freePort;
}
