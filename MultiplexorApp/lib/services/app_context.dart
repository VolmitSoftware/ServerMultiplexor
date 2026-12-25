import '../models/consumer_profile.dart';
import 'consumer_service.dart';
import 'environment_service.dart';
import 'machines/machine_links.dart';
import 'machines/machine_store.dart';
import 'manager_context.dart';
import 'passthrough_service.dart';
import 'profiling/remote_profiler_host_store.dart';
import 'profiling/remote_profiler_service.dart';
import 'profiling/remote_profiler_host.dart';
import 'pterodactyl/pterodactyl_credential_store.dart';
import 'pterodactyl/pterodactyl_history_service.dart';
import 'pterodactyl/pterodactyl_native_local_instance_gateway.dart';
import 'pterodactyl/pterodactyl_profile_store.dart';
import 'pterodactyl/pterodactyl_service.dart';
import 'pterodactyl/pterodactyl_smb_service.dart';
import 'pterodactyl/pterodactyl_transfer_service.dart';

late final ManagerContext appContext;
late final ConsumerService consumerService;
late final EnvironmentService environmentService;
late final PassthroughService passthroughService;
late final MachineLinks machineLinks;
late final PterodactylService pterodactylService;
late final PterodactylHistoryService pterodactylHistoryService;
late final PterodactylSmbService pterodactylSmbService;
late final PterodactylTransferService pterodactylTransferService;

SshRemoteProfilerGateway remoteProfilerGateway(String profileId) =>
    SshRemoteProfilerGateway(
      pterodactyl: pterodactylService,
      profileId: profileId,
      hosts: RemoteProfilerHostStore(appContext.metadataDir),
    );

RemoteProfilerService remoteProfilerService(String profileId) =>
    RemoteProfilerService(
      gateway: remoteProfilerGateway(profileId),
      stateDirectory: '${appContext.globalStateDir}/profiling',
    );

void initializeAppContext({
  String? requestedConsumer,
  bool verbose = false,
  String? rootOverride,
}) {
  final rootDir = ManagerContext.detectRoot(explicitRoot: rootOverride);
  final profile = ConsumerProfile.parse(requestedConsumer);

  appContext = ManagerContext(
    rootDir: rootDir,
    verbose: verbose,
    requestedConsumer: profile,
  );

  consumerService = ConsumerService(appContext);
  environmentService = EnvironmentService(
    context: appContext,
    consumerService: consumerService,
  );
  environmentService.bootstrap();
  passthroughService = PassthroughService(appContext, consumerService);
  machineLinks = MachineLinks(MachineStore(appContext.metadataDir));
  pterodactylService = PterodactylService(
    profileStore: PterodactylProfileStore(appContext.metadataDir),
    credentialStore: PterodactylCredentialStore(appContext.metadataDir),
  );
  pterodactylHistoryService = PterodactylHistoryService(
    appContext.globalStateDir,
  );
  pterodactylSmbService = PterodactylSmbService(
    metadataDirectoryPath: appContext.metadataDir,
    loadProfile: pterodactylService.profile,
    loadServers: pterodactylService.listServers,
    loadPanelUsername: pterodactylService.accountUsername,
    ensureSshPublicKey: pterodactylService.ensureAccountSshPublicKey,
  );
  pterodactylTransferService = PterodactylTransferService(
    metadataDirectoryPath: appContext.metadataDir,
    drive: pterodactylSmbService,
    remote: pterodactylService,
    localInstances: PterodactylNativeLocalInstanceGateway(
      passthrough: passthroughService,
      loadConsumer: () => passthroughService.effectiveConsumer,
    ),
  );
}
