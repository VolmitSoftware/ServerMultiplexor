@TestOn('!windows')
library;

import 'dart:io';

import 'package:multiplexor/services/machines/machine_uploads.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('leftovers that cannot be deleted do not stop the others', () {
    final Directory state = Directory.systemTemp.createTempSync('mx-uploads-');
    final MachineUploads uploads = MachineUploads(state.path);
    final Directory held = Directory(p.join(uploads.directory.path, 'held'));
    for (final String name in <String>['first', 'held', 'last']) {
      File(
        p.join(uploads.directory.path, name, 'a.jar'),
      ).createSync(recursive: true);
    }
    Process.runSync('chmod', <String>['555', held.path]);
    addTearDown(() {
      Process.runSync('chmod', <String>['755', held.path]);
      state.deleteSync(recursive: true);
    });

    uploads.prune();
    expect(uploads.directory.listSync(), hasLength(3));
    uploads.prune(now: DateTime.now().add(const Duration(days: 2)));
    expect(uploads.directory.listSync().single.path, held.path);
  });
}
