import 'package:multiplexor/models/backup_summary.dart';
import 'package:multiplexor/models/build_version_catalog.dart';
import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/passthrough_service.dart';
import 'package:multiplexor/utils/process_runner.dart';
import 'package:test/fake.dart';

/// Records the commands a flow runs and answers them from a script. A command
/// without an answer succeeds and prints nothing.
final class FakeCommands extends Fake implements PassthroughService {
  final List<String> calls = <String>[];
  final Map<String, CapturedResult> _answers = <String, CapturedResult>{};
  final Map<String, List<BackupSummary>> backups =
      <String, List<BackupSummary>>{};
  final Map<String, InstalledServerSoftware> software =
      <String, InstalledServerSoftware>{};
  Map<int, List<String>> ports = <int, List<String>>{};
  int freePort = 25565;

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
  Future<CapturedResult> capture(List<String> args) async {
    final String command = args.join(' ');
    calls.add(command);
    return _answers[command] ??
        CapturedResult(exitCode: 0, stdout: '', stderr: '');
  }

  @override
  Future<int> run(List<String> args) async => (await capture(args)).exitCode;

  @override
  Future<String?> captureStdoutLine(List<String> args) async {
    final CapturedResult result = await capture(args);
    final String text = result.stdout.trim();
    return !result.success || text.isEmpty ? null : text.split('\n').last;
  }

  @override
  InstalledServerSoftware? installedServerSoftware(
    ConsumerProfile profile,
    String instance,
  ) => software[instance];

  @override
  List<BackupSummary> listBackups(String instance) =>
      backups[instance] ?? const <BackupSummary>[];

  @override
  Map<int, List<String>> configuredInstancePorts() => ports;

  @override
  Future<int> availableInstancePort(String instance) async => freePort;
}
