import 'dart:io';

import 'package:multiplexor/services/projects/project_remote.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_models.dart';
import 'package:path/path.dart' as p;

/// One upload a [FakeProjectRemote] received.
class FakeUpload {
  const FakeUpload(this.server, this.jars, this.directory, this.restart);

  final String server;
  final List<File> jars;
  final String directory;
  final bool restart;
}

/// A panel with one connection, `main`, and one server, Survival.
class FakeProjectRemote implements ProjectRemote {
  List<ProjectRemoteConnection> saved = <ProjectRemoteConnection>[
    const ProjectRemoteConnection(id: 'main', name: 'Main panel'),
  ];
  final List<String> resolved = <String>[];
  final List<FakeUpload> uploads = <FakeUpload>[];
  Object? failure;

  @override
  List<ProjectRemoteConnection> connections() => saved;

  @override
  String? activeConnection() => saved.firstOrNull?.id;

  @override
  Future<List<ProjectRemoteServer>> servers(String connection) async =>
      <ProjectRemoteServer>[
        const ProjectRemoteServer(identifier: 'a1b2c3d4', name: 'Survival'),
      ];

  @override
  Future<ProjectRemoteServer> resolveServer(
    String connection,
    String selector,
  ) async {
    resolved.add(selector);
    return const ProjectRemoteServer(identifier: 'a1b2c3d4', name: 'Survival');
  }

  @override
  Future<PterodactylUploadResult> upload({
    required String connection,
    required String server,
    required List<File> jars,
    required String directory,
    required bool restart,
  }) async {
    if (failure != null) throw failure!;
    uploads.add(FakeUpload(server, jars, directory, restart));
    return PterodactylUploadResult(
      serverIdentifier: server,
      serverName: 'Survival',
      directory: directory,
      uploaded: jars.map((File jar) => p.basename(jar.path)),
      replaced: <String>['iris-old.jar'],
      restarted: restart,
    );
  }
}
