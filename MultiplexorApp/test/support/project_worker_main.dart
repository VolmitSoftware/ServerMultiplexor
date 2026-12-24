import 'dart:io';

import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_store.dart';
import 'package:multiplexor/services/projects/project_worker.dart';

/// `projects worker <run>` without compiling the rest of the command line.
Future<void> main(List<String> arguments) async {
  ProjectStore store = ProjectStore(arguments.first);
  exit(
    await ProjectWorker(
      store,
      projectReadJson(store.runFile(arguments.last)),
    ).execute(),
  );
}
