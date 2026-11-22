import 'dart:io';

import '../manager_context.dart';
import '../pterodactyl/pterodactyl_credential_store.dart';
import '../pterodactyl/pterodactyl_errors.dart';
import '../pterodactyl/pterodactyl_models.dart';
import '../pterodactyl/pterodactyl_profile.dart';
import '../pterodactyl/pterodactyl_profile_store.dart';
import '../pterodactyl/pterodactyl_service.dart';
import 'project_process.dart';

/// A saved Remote (Pterodactyl panel) connection.
class ProjectRemoteConnection {
  const ProjectRemoteConnection({required this.id, required this.name});

  final String id;
  final String name;
}

/// A panel server a remote destination uploads to.
class ProjectRemoteServer {
  const ProjectRemoteServer({required this.identifier, required this.name});

  final String identifier;
  final String name;
}

/// A server picked for a remote destination, with the connection it is on.
class ProjectRemotePick {
  const ProjectRemotePick({required this.connection, required this.server});

  final String connection;
  final ProjectRemoteServer server;
}

/// Says how to add a Remote connection when none is saved.
const String projectNoRemoteConnection =
    'No Remote connection. Add one with ./start.sh remote connect '
    '--url <https://panel>, or open Remote and choose Connection.';

/// The Remote connections project delivery can upload through.
abstract interface class ProjectRemote {
  List<ProjectRemoteConnection> connections();

  /// The connection commands use when none is named, or null.
  String? activeConnection();

  Future<List<ProjectRemoteServer>> servers(String connection);

  /// Resolves a short identifier, UUID or unique name to one server.
  Future<ProjectRemoteServer> resolveServer(String connection, String selector);

  /// Uploads [jars] into [directory], replacing older copies of the same
  /// plugins; restarts a running server when [restart] is set.
  Future<PterodactylUploadResult> upload({
    required String connection,
    required String server,
    required List<File> jars,
    required String directory,
    required bool restart,
  });
}

/// Plain text for a failed Remote call: the panel summary for panel errors,
/// the message otherwise.
String projectRemoteFailure(Object error) => error is PterodactylException
    ? pterodactylFailureSummary(error)
    : error is ArgumentError
    ? '${error.message}'
    : projectErrorText(error);

/// [ProjectRemote] over the workspace's saved panel connections, built the
/// way the CLI builds its Pterodactyl service.
class PterodactylProjectRemote implements ProjectRemote {
  PterodactylProjectRemote(String workspace)
    : _service = _serviceFor(
        ManagerContext(rootDir: workspace, verbose: false).metadataDir,
      );

  final PterodactylService _service;

  static PterodactylService _serviceFor(String metadata) => PterodactylService(
    profileStore: PterodactylProfileStore(metadata),
    credentialStore: PterodactylCredentialStore(metadata),
  );

  @override
  List<ProjectRemoteConnection> connections() => <ProjectRemoteConnection>[
    for (PterodactylProfile profile in _service.listProfiles())
      ProjectRemoteConnection(id: profile.id, name: profile.name),
  ];

  @override
  String? activeConnection() => _service.activeProfile()?.id;

  @override
  Future<List<ProjectRemoteServer>> servers(String connection) async =>
      <ProjectRemoteServer>[
        for (PterodactylClientServer server in await _service.listServers(
          connection,
        ))
          ProjectRemoteServer(identifier: server.identifier, name: server.name),
      ];

  @override
  Future<ProjectRemoteServer> resolveServer(
    String connection,
    String selector,
  ) async {
    PterodactylClientServer server = await _service.resolveServer(
      connection,
      selector,
    );
    return ProjectRemoteServer(
      identifier: server.identifier,
      name: server.name,
    );
  }

  @override
  Future<PterodactylUploadResult> upload({
    required String connection,
    required String server,
    required List<File> jars,
    required String directory,
    required bool restart,
  }) => _service.uploadPlugins(
    profileId: connection,
    server: server,
    jars: jars,
    directory: directory,
    restart: restart,
  );
}
