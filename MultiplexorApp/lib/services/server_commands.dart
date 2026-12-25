import '../models/backup_summary.dart';
import '../models/build_version_catalog.dart';
import '../models/consumer_profile.dart';
import '../utils/process_runner.dart';

typedef DropinFolder = ({String path, List<String> jars});

/// The commands of one workspace, on this computer or on another machine.
abstract interface class ServerCommands {
  ConsumerProfile get effectiveConsumer;

  void setConsumerOverride(ConsumerProfile? profile);

  /// Closes pooled RCON connections held for live dashboard metrics.
  void disposeRcon();

  /// Runs [args] on this terminal and returns the exit code.
  Future<int> run(List<String> args);

  /// Runs [args] without a terminal. A failure is a result, never an error.
  Future<CapturedResult> capture(List<String> args);

  Future<InstalledServerSoftware?> installedServerSoftware(
    ConsumerProfile profile,
    String instance,
  );

  Future<BuildVersionCatalog> serverVersions(String type);

  /// The platform [instance] was created as, null when that is not recorded.
  Future<String?> serverType(String instance);

  /// The drop-in folder of this platform and the jars in it.
  Future<DropinFolder> dropins();

  Future<List<BackupSummary>> listBackups(String instance);

  /// The servers configured for each port, as `platform/name`.
  Future<Map<int, List<String>>> configuredInstancePorts();

  Future<int> availableInstancePort(String instance);

  /// Makes a file of this computer readable for [run] and [capture], and
  /// returns the path they have to use.
  Future<String> place(String localPath);
}

extension ServerCommandOutput on ServerCommands {
  /// The last printed line, or null when the command failed or was silent.
  Future<String?> captureStdoutLine(List<String> args) async {
    final CapturedResult result = await capture(args);
    if (!result.success) return null;
    return result.stdout
        .split('\n')
        .map((String line) => line.trim())
        .where((String line) => line.isNotEmpty)
        .lastOrNull;
  }
}
