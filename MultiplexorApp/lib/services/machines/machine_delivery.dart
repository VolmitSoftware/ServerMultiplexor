import 'dart:io';

import 'package:path/path.dart' as p;

import '../manager_context.dart';
import '../projects/project_deployment.dart';
import '../projects/project_model.dart';
import '../projects/project_store.dart';
import 'machine_protocol.dart';
import 'machine_server.dart';
import 'machine_uploads.dart';

/// Installs the jars another Multiplexor built, with the rules for local
/// deliveries.
Map<String, MachineHandler> machineDeliveryHandlers(ManagerContext context) {
  final ProjectDeployment deployment = ProjectDeployment(
    ProjectStore(context.rootDir),
  );
  final String uploads = MachineUploads(context.globalStateDir).directory.path;
  // The ID means nothing here: it is the sender's name for this machine.
  Map<String, Object?> destinationOf(MachineFrame request) =>
      <String, Object?>{...projectObject(request.head['destination'])}
        ..remove('machine');
  return <String, MachineHandler>{
    'delivery.resolve': (MachineFrame request) async =>
        MachineFrame(<String, Object?>{
          'result': await deployment.resolve(destinationOf(request)),
        }),
    'delivery.install': (MachineFrame request) async {
      final List<Map<String, Object?>> artifacts = <Map<String, Object?>>[
        for (final Object? item in request.value<List<Object?>>('artifacts'))
          projectObject(item),
      ];
      final bool preview = request.value<bool>('preview');
      final List<Directory> received = <Directory>[
        if (!preview)
          for (final Map<String, Object?> artifact in artifacts)
            File(artifact['source']! as String).parent,
      ];
      if (received.any((Directory it) => p.dirname(it.path) != uploads)) {
        throw const FormatException('Only sent jars can be installed');
      }
      try {
        return MachineFrame(<String, Object?>{
          'result': await deployment.receive(
            destinationOf(request),
            artifacts,
            preview: preview,
          ),
        });
      } finally {
        for (final Directory folder in received) {
          await folder.delete(recursive: true);
        }
      }
    },
  };
}
