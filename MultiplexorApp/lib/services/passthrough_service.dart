import '../models/build_version_catalog.dart';
import '../models/consumer_profile.dart';
import '../models/backup_summary.dart';
import '../utils/process_runner.dart';
import 'consumer_service.dart';
import 'manager_context.dart';
import 'native_command_service.dart';
import 'server_commands.dart';

/// The commands of the workspace on this computer.
class PassthroughService implements ServerCommands {
  PassthroughService(
    this.context,
    this.consumerService, {
    NativeCommandService? native,
  }) : _native =
           native ??
           NativeCommandService(
             context: context,
             consumerService: consumerService,
           );

  final ManagerContext context;
  final ConsumerService consumerService;
  final NativeCommandService _native;
  ConsumerProfile? _consumerOverride;

  bool get hasLegacyBackend => context.hasLegacyBackend;

  @override
  ConsumerProfile get effectiveConsumer =>
      _consumerOverride ??
      context.requestedConsumer ??
      consumerService.readActive();

  @override
  void setConsumerOverride(ConsumerProfile? profile) {
    _consumerOverride = profile;
    _native.setConsumerOverride(profile);
  }

  @override
  void disposeRcon() {
    _native.disposeRcon();
  }

  @override
  Future<int> run(List<String> args) async {
    final native = await _native.execute(args, stream: true);
    return native.exitCode;
  }

  @override
  Future<CapturedResult> capture(List<String> args) async {
    return _native.execute(args, stream: false);
  }

  @override
  Future<InstalledServerSoftware?> installedServerSoftware(
    ConsumerProfile profile,
    String instance,
  ) async => _native.installedServerSoftware(profile, instance);

  @override
  Future<BuildVersionCatalog> serverVersions(String type) =>
      _native.serverVersions(type);

  @override
  Future<String?> serverType(String instance) async =>
      _native.serverType(effectiveConsumer, instance);

  @override
  Future<DropinFolder> dropins() async => _native.dropins();

  @override
  Future<List<BackupSummary>> listBackups(String instance) async =>
      _native.listBackups(instance);

  @override
  Future<Map<int, List<String>>> configuredInstancePorts() async =>
      _native.configuredInstancePorts();

  @override
  Future<int> availableInstancePort(String instance) =>
      _native.availableInstancePort(instance);

  @override
  Future<String> place(String localPath) async => localPath;

  Future<CapturedResult> createIsolatedTransferInstance(
    String name, {
    required String creationToken,
  }) => _native.createIsolatedTransferInstance(
    name,
    creationToken: creationToken,
  );

  bool cleanupPartialTransferInstance(
    String name, {
    required String creationToken,
  }) => _native.cleanupPartialTransferInstance(
    name,
    creationToken: creationToken,
  );
}
