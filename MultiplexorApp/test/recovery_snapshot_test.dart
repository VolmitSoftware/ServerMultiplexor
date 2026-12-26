import 'dart:io';

import 'package:multiplexor/services/recovery_snapshot.dart';
import 'package:multiplexor/services/runtime_stop.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  setUp(() {
    root = Directory.systemTemp.createTempSync('recovery-snapshot-test-');
  });
  tearDown(() {
    root.deleteSync(recursive: true);
  });

  test(
    'snapshot materializes file and directory links and empty directories',
    () async {
      final Directory source = Directory('${root.path}/source')..createSync();
      final Directory shared = Directory('${root.path}/shared')..createSync();
      File('${shared.path}/pack.json').writeAsStringSync('original');
      Directory('${source.path}/empty').createSync();
      final File jar = File('${root.path}/build.jar')..writeAsStringSync('jar');
      Link('${source.path}/server.jar').createSync(jar.path);
      Link('${source.path}/packs').createSync(shared.path);
      final Directory snapshot = Directory('${root.path}/snapshot');
      await RecoverySnapshot.copy(source, snapshot);
      final List<Map<String, Object>> entries = await RecoverySnapshot.entries(
        snapshot,
      );
      jar.deleteSync();
      shared.deleteSync(recursive: true);
      await RecoverySnapshot.verify(snapshot, entries);
      expect(File('${snapshot.path}/server.jar').readAsStringSync(), 'jar');
      expect(
        File('${snapshot.path}/packs/pack.json').readAsStringSync(),
        'original',
      );
      expect(Directory('${snapshot.path}/empty').existsSync(), isTrue);
    },
    skip: Platform.isWindows,
  );

  test('broken external dependency and link cycles fail capture', () async {
    final Directory source = Directory('${root.path}/source')..createSync();
    final Link link = Link('${source.path}/link')
      ..createSync('${root.path}/missing');
    await expectLater(
      RecoverySnapshot.copy(source, Directory('${root.path}/missing-copy')),
      throwsA(isA<FileSystemException>()),
    );
    link.deleteSync();
    link.createSync(source.path);
    await expectLater(
      RecoverySnapshot.copy(source, Directory('${root.path}/cycle-copy')),
      throwsA(isA<FileSystemException>()),
    );
  }, skip: Platform.isWindows);

  test(
    'verify rejects changes, extra files, links, and missing directories',
    () async {
      final Directory snapshot = Directory('${root.path}/snapshot')
        ..createSync();
      final File file = File('${snapshot.path}/data')
        ..writeAsStringSync('before');
      final Directory empty = Directory('${snapshot.path}/empty')..createSync();
      final List<Map<String, Object>> entries = await RecoverySnapshot.entries(
        snapshot,
      );
      file.writeAsStringSync('changed');
      await expectLater(
        RecoverySnapshot.verify(snapshot, entries),
        throwsFormatException,
      );
      file.writeAsStringSync('before');
      final File extra = File('${snapshot.path}/extra')
        ..writeAsStringSync('extra');
      await expectLater(
        RecoverySnapshot.verify(snapshot, entries),
        throwsFormatException,
      );
      extra.deleteSync();
      empty.deleteSync();
      await expectLater(
        RecoverySnapshot.verify(snapshot, entries),
        throwsFormatException,
      );
      empty.createSync();
      if (!Platform.isWindows) {
        file.deleteSync();
        Link(file.path).createSync('${root.path}/outside');
        await expectLater(
          RecoverySnapshot.verify(snapshot, entries),
          throwsA(isA<FileSystemException>()),
        );
      }
    },
  );

  test('failed installation bookkeeping restores the old tree', () async {
    final Directory target = Directory('${root.path}/target')..createSync();
    File('${target.path}/world').writeAsStringSync('old');
    final Directory prepared = Directory('${root.path}/prepared')..createSync();
    File('${prepared.path}/world').writeAsStringSync('new');
    await expectLater(
      RecoverySnapshot.replace(
        prepared,
        target,
        afterInstall: () => throw StateError('failure'),
      ),
      throwsStateError,
    );
    expect(File('${target.path}/world').readAsStringSync(), 'old');
  });

  test(
    'the caller keeps running while a snapshot is made and checked',
    () async {
      final Directory source = Directory('${root.path}/source')..createSync();
      File('${source.path}/world').writeAsStringSync('data');
      final Directory snapshot = Directory('${root.path}/snapshot');
      // Work that blocks the caller is done before the event loop turns once.
      Future<bool> waited(Future<Object?> work) async {
        bool done = false;
        final Future<void> finished = work.then((Object? _) {
          done = true;
        });
        for (int i = 0; i < 100; i++) {
          await Future<void>.value();
        }
        final bool free = !done;
        await finished;
        return free;
      }

      expect(await waited(RecoverySnapshot.copy(source, snapshot)), isTrue);
      final Future<List<Map<String, Object>>> entries =
          RecoverySnapshot.entries(snapshot);
      expect(await waited(entries), isTrue);
      expect(
        await waited(RecoverySnapshot.verify(snapshot, await entries)),
        isTrue,
      );
    },
  );

  test('consistent shutdown times out without forcing the process', () async {
    bool forced = false;
    await expectLater(
      stopRuntime(
        requestStop: () async {},
        isStopped: () async => false,
        forceStop: () async {
          forced = true;
        },
        timeout: const Duration(milliseconds: 20),
        allowForce: false,
      ),
      throwsA(isA<Exception>()),
    );
    expect(forced, isFalse);
  });
}
