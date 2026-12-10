import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_transfer_files.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_transfer_link_store.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_transfer_models.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_transfer_path_policy.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_transfer_service.dart';
import 'package:multiplexor/services/storage_settings.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('transfer file engine', () {
    test(
      'hashes four files concurrently and preserves manifest order',
      () async {
        final Directory root = Directory.systemTemp.createTempSync(
          'multiplexor-hash-pool-',
        );
        addTearDown(() => root.deleteSync(recursive: true));
        for (int index = 0; index < 6; index++) {
          _write(root.path, '$index.txt', 'contents-$index');
        }
        final _ControlledFileHasher hasher = _ControlledFileHasher();
        addTearDown(hasher.releaseAll);
        final PterodactylTransferFileEngine engine =
            PterodactylTransferFileEngine(fileHasher: hasher.hash);
        final Future<PterodactylTransferFileManifest> scanning = engine.scan(
          root.path,
        );
        await hasher.started[3].future.timeout(const Duration(seconds: 2));
        expect(hasher.active, 4);
        hasher.release[1].complete();
        await hasher.started[4].future.timeout(const Duration(seconds: 2));
        expect(hasher.release.first.isCompleted, isFalse);
        hasher.releaseAll();

        final PterodactylTransferFileManifest manifest = await scanning;
        expect(hasher.maximumActive, 4);
        expect(hasher.active, 0);
        expect(manifest.files.keys, <String>[
          '0.txt',
          '1.txt',
          '2.txt',
          '3.txt',
          '4.txt',
          '5.txt',
        ]);
        for (int index = 0; index < 6; index++) {
          expect(
            manifest.files['$index.txt']!.sha256,
            sha256.convert(utf8.encode('contents-$index')).toString(),
          );
        }
      },
    );

    test('hashing failure drains file reads before the scan fails', () async {
      final Directory root = Directory.systemTemp.createTempSync(
        'multiplexor-hash-drain-',
      );
      addTearDown(() => root.deleteSync(recursive: true));
      for (int index = 0; index < 6; index++) {
        _write(root.path, '$index.txt', 'contents-$index');
      }
      final _ControlledFileHasher hasher = _ControlledFileHasher(
        failedIndex: 0,
      );
      addTearDown(hasher.releaseAll);
      final PterodactylTransferFileEngine engine =
          PterodactylTransferFileEngine(fileHasher: hasher.hash);
      bool settled = false;
      final Future<void> failure = expectLater(
        engine.scan(root.path).whenComplete(() => settled = true),
        throwsStateError,
      );
      await hasher.started[3].future.timeout(const Duration(seconds: 2));
      hasher.release[0].complete();
      await hasher.started[4].future.timeout(const Duration(seconds: 2));
      expect(settled, isFalse);
      hasher.release[4].complete();
      await hasher.started[5].future.timeout(const Duration(seconds: 2));
      expect(settled, isFalse);
      hasher.releaseAll();

      await failure;
      expect(
        hasher.started.every((Completer<void> item) => item.isCompleted),
        isTrue,
      );
      expect(hasher.active, 0);
      expect(settled, isTrue);
    });

    test(
      'shared exclusion policy covers nested transfer artifacts exactly',
      () {
        for (final String path in <String>[
          '.multiplexor-transfer/pending',
          'world/.multiplexor-transfer/pending',
          '.server.properties.multiplexor-a1.part',
          'world/.level.dat.multiplexor-a1-stage.part',
          'world/session.lock',
          'multiplexor-restart.cmd',
        ]) {
          expect(
            PterodactylTransferPathPolicy.excludes(path),
            isTrue,
            reason: path,
          );
        }
        for (final String path in <String>[
          'world/logs/data.txt',
          'world/.multiplexor-transferable/data.txt',
          'world/level.dat.multiplexor-a1.part',
          'world/.level.dat.multiplexor-.part',
          'world/SESSION.LOCK',
        ]) {
          expect(
            PterodactylTransferPathPolicy.excludes(path),
            isFalse,
            reason: path,
          );
        }
      },
    );

    test('produces deterministic update and mirror diffs', () async {
      final Directory temporary = Directory.systemTemp.createTempSync(
        'multiplexor-transfer-diff-',
      );
      addTearDown(() => temporary.deleteSync(recursive: true));
      final Directory source = Directory(p.join(temporary.path, 'source'))
        ..createSync();
      final Directory target = Directory(p.join(temporary.path, 'target'))
        ..createSync();
      _write(source.path, 'same.txt', 'same');
      _write(source.path, 'changed.txt', 'new');
      _write(source.path, 'new.txt', 'added');
      _write(target.path, 'same.txt', 'same');
      _write(target.path, 'changed.txt', 'old');
      _write(target.path, 'remote-only.txt', 'keep');
      const PterodactylTransferFileEngine engine =
          PterodactylTransferFileEngine();

      final PterodactylTransferFileManifest sourceManifest = await engine.scan(
        source.path,
      );
      final PterodactylTransferFileManifest secondManifest = await engine.scan(
        source.path,
      );
      final PterodactylTransferFileManifest targetManifest = await engine.scan(
        target.path,
      );
      final List<PterodactylTransferChange> update = engine.diff(
        source: sourceManifest,
        target: targetManifest,
        mode: PterodactylTransferMode.update,
      );
      final List<PterodactylTransferChange> mirror = engine.diff(
        source: sourceManifest,
        target: targetManifest,
        mode: PterodactylTransferMode.mirror,
      );

      expect(secondManifest.fingerprint, sourceManifest.fingerprint);
      expect(
        update.map((PterodactylTransferChange change) => change.path),
        <String>['changed.txt', 'new.txt'],
      );
      expect(
        update.map((PterodactylTransferChange change) => change.kind),
        <PterodactylTransferChangeKind>[
          PterodactylTransferChangeKind.update,
          PterodactylTransferChangeKind.add,
        ],
      );
      expect(
        mirror.last,
        isA<PterodactylTransferChange>()
            .having(
              (PterodactylTransferChange change) => change.path,
              'path',
              'remote-only.txt',
            )
            .having(
              (PterodactylTransferChange change) => change.kind,
              'kind',
              PterodactylTransferChangeKind.delete,
            ),
      );
    });

    test('represents and applies empty directory tree deltas', () async {
      final Directory temporary = Directory.systemTemp.createTempSync(
        'multiplexor-transfer-empty-directories-',
      );
      addTearDown(() => temporary.deleteSync(recursive: true));
      final Directory source = Directory(p.join(temporary.path, 'source'))
        ..createSync();
      final Directory target = Directory(p.join(temporary.path, 'target'))
        ..createSync();
      Directory(
        p.join(source.path, 'new-empty', 'nested'),
      ).createSync(recursive: true);
      Directory(
        p.join(target.path, 'remote-empty', 'nested'),
      ).createSync(recursive: true);
      const PterodactylTransferFileEngine engine =
          PterodactylTransferFileEngine();
      final PterodactylTransferFileManifest sourceManifest = await engine.scan(
        source.path,
      );
      final PterodactylTransferFileManifest targetManifest = await engine.scan(
        target.path,
      );

      final List<PterodactylTransferChange> update = engine.diff(
        source: sourceManifest,
        target: targetManifest,
        mode: PterodactylTransferMode.update,
      );
      final List<PterodactylTransferChange> mirror = engine.diff(
        source: sourceManifest,
        target: targetManifest,
        mode: PterodactylTransferMode.mirror,
      );

      expect(
        update
            .where(
              (PterodactylTransferChange change) =>
                  change.entryKind == PterodactylTransferEntryKind.directory,
            )
            .map((PterodactylTransferChange change) => change.path),
        <String>['new-empty', 'new-empty/nested'],
      );
      expect(
        mirror
            .where(
              (PterodactylTransferChange change) =>
                  change.entryKind == PterodactylTransferEntryKind.directory &&
                  change.kind == PterodactylTransferChangeKind.delete,
            )
            .map((PterodactylTransferChange change) => change.path),
        <String>['remote-empty', 'remote-empty/nested'],
      );
      expect(sourceManifest.fingerprint, isNot(targetManifest.fingerprint));

      await engine.apply(
        source: sourceManifest,
        targetRootPath: target.path,
        changes: mirror,
        operationId: 'empty-directories',
      );
      expect(
        Directory(p.join(target.path, 'new-empty', 'nested')).existsSync(),
        isTrue,
      );
      expect(
        Directory(p.join(target.path, 'remote-empty')).existsSync(),
        isFalse,
      );
      expect(
        engine.diff(
          source: sourceManifest,
          target: await engine.scan(target.path),
          mode: PterodactylTransferMode.mirror,
        ),
        isEmpty,
      );
    });

    test(
      'excluded descendants protect their parent from mirror deletion',
      () async {
        final Directory temporary = Directory.systemTemp.createTempSync(
          'multiplexor-transfer-protected-directory-',
        );
        addTearDown(() => temporary.deleteSync(recursive: true));
        final Directory source = Directory(p.join(temporary.path, 'source'))
          ..createSync();
        final Directory target = Directory(p.join(temporary.path, 'target'))
          ..createSync();
        _write(target.path, 'world/session.lock', 'runtime lock');
        const PterodactylTransferFileEngine engine =
            PterodactylTransferFileEngine();
        final PterodactylTransferFileManifest sourceManifest = await engine
            .scan(source.path, exclude: PterodactylTransferPathPolicy.excludes);
        final PterodactylTransferFileManifest targetManifest = await engine
            .scan(target.path, exclude: PterodactylTransferPathPolicy.excludes);

        expect(targetManifest.excludedContentDirectories, contains('world'));
        expect(
          engine.diff(
            source: sourceManifest,
            target: targetManifest,
            mode: PterodactylTransferMode.mirror,
          ),
          isEmpty,
        );
      },
    );

    test('dereferences only instance or explicit safe content roots', () async {
      if (Platform.isWindows) return;
      final Directory temporary = Directory.systemTemp.createTempSync(
        'multiplexor-transfer-links-',
      );
      addTearDown(() => temporary.deleteSync(recursive: true));
      final Directory instance = Directory(
        p.join(temporary.path, 'external-instance'),
      )..createSync();
      final Directory builds = Directory(p.join(temporary.path, 'builds'))
        ..createSync();
      final Directory privateKeys = Directory(
        p.join(temporary.path, '.multiplexor', 'pterodactyl-smb', 'keys'),
      )..createSync(recursive: true);
      _write(builds.path, 'server.jar', 'jar');
      _write(instance.path, 'internal.txt', 'inside');
      _write(privateKeys.path, 'panel.ed25519', 'private');
      Link(
        p.join(instance.path, 'server.jar'),
      ).createSync(p.join(builds.path, 'server.jar'));
      Link(
        p.join(instance.path, 'internal-link.txt'),
      ).createSync(p.join(instance.path, 'internal.txt'));
      const PterodactylTransferFileEngine engine =
          PterodactylTransferFileEngine();

      final PterodactylTransferFileManifest safe = await engine.scan(
        instance.path,
        allowSymlinks: true,
        allowedSymlinkRoots: <String>[builds.path],
      );
      expect(safe.files['server.jar']!.size, 3);
      expect(safe.files['internal-link.txt']!.size, 6);

      Link(
        p.join(instance.path, 'private-key'),
      ).createSync(p.join(privateKeys.path, 'panel.ed25519'));
      await expectLater(
        engine.scan(
          instance.path,
          allowSymlinks: true,
          allowedSymlinkRoots: <String>[builds.path],
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('replaces a destination link without writing through it', () async {
      if (Platform.isWindows) return;
      final Directory temporary = Directory.systemTemp.createTempSync(
        'multiplexor-transfer-destination-link-',
      );
      addTearDown(() => temporary.deleteSync(recursive: true));
      final Directory source = Directory(p.join(temporary.path, 'source'))
        ..createSync();
      final Directory target = Directory(p.join(temporary.path, 'target'))
        ..createSync();
      final File shared = File(p.join(temporary.path, 'shared.json'))
        ..writeAsStringSync('shared');
      _write(source.path, 'ops.json', 'pulled');
      Link(p.join(target.path, 'ops.json')).createSync(shared.path);
      const PterodactylTransferFileEngine engine =
          PterodactylTransferFileEngine();
      final PterodactylTransferFileManifest sourceManifest = await engine.scan(
        source.path,
      );
      final PterodactylTransferFileManifest targetManifest = await engine.scan(
        target.path,
        allowSymlinks: true,
        allowedSymlinkRoot: temporary.path,
      );

      await engine.apply(
        source: sourceManifest,
        targetRootPath: target.path,
        changes: engine.diff(
          source: sourceManifest,
          target: targetManifest,
          mode: PterodactylTransferMode.update,
        ),
        operationId: 'test',
        replaceDestinationLinks: true,
      );

      expect(shared.readAsStringSync(), 'shared');
      expect(
        FileSystemEntity.typeSync(
          p.join(target.path, 'ops.json'),
          followLinks: false,
        ),
        FileSystemEntityType.file,
      );
      expect(
        File(p.join(target.path, 'ops.json')).readAsStringSync(),
        'pulled',
      );
    });
  });

  test('link store uses collision-safe adjacent metadata files', () {
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-transfer-link-store-',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    const PterodactylTransferLinkStore store = PterodactylTransferLinkStore();
    final DateTime firstTime = DateTime.utc(2026, 1, 1);
    final PterodactylRemoteLink first = PterodactylRemoteLink(
      profileId: 'panel',
      serverIdentifier: 'one',
      serverUuid: 'uuid-one',
      serverName: 'One',
      localInstanceName: 'local',
      localConsumer: 'plugin',
      linkedAt: firstTime,
      lastTransferredAt: firstTime,
    );
    store.save(temporary.path, first);
    File(
      p.join(
        temporary.path,
        '${PterodactylTransferLinkStore.fileName}.previous',
      ),
    ).writeAsStringSync('blocked');

    File(
      p.join(temporary.path, '${PterodactylTransferLinkStore.fileName}.tmp'),
    ).writeAsStringSync('unrelated fixed collision');

    store.save(
      temporary.path,
      PterodactylRemoteLink(
        profileId: 'panel',
        serverIdentifier: 'two',
        serverUuid: 'uuid-two',
        serverName: 'Two',
        localInstanceName: 'local',
        localConsumer: 'plugin',
        linkedAt: firstTime,
        lastTransferredAt: firstTime,
      ),
    );

    expect(store.load(temporary.path)!.serverIdentifier, 'two');
    expect(
      File(
        p.join(temporary.path, '${PterodactylTransferLinkStore.fileName}.tmp'),
      ).readAsStringSync(),
      'unrelated fixed collision',
    );
    expect(
      Directory(temporary.path)
          .listSync(followLinks: false)
          .map((FileSystemEntity entity) => p.basename(entity.path))
          .where(
            (String name) =>
                name.startsWith(
                  '${PterodactylTransferLinkStore.fileName}.tmp.',
                ) ||
                name.startsWith(
                  '${PterodactylTransferLinkStore.fileName}.previous.',
                ),
          ),
      isEmpty,
    );
  });

  test('link store refuses link metadata symlinks without touching target', () {
    if (Platform.isWindows) return;
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-transfer-link-symlink-',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    final File outside = File(
      p.join(temporary.parent.path, 'outside-link.json'),
    )..writeAsStringSync('keep outside');
    addTearDown(() {
      if (outside.existsSync()) outside.deleteSync();
    });
    Link(
      p.join(temporary.path, PterodactylTransferLinkStore.fileName),
    ).createSync(outside.path);
    const PterodactylTransferLinkStore store = PterodactylTransferLinkStore();

    expect(() => store.load(temporary.path), throwsStateError);
    expect(
      () => store.save(
        temporary.path,
        PterodactylRemoteLink(
          profileId: 'panel',
          serverIdentifier: 'one',
          serverUuid: 'uuid-one',
          serverName: 'One',
          localInstanceName: 'local',
          localConsumer: 'plugin',
          linkedAt: DateTime.utc(2026),
          lastTransferredAt: DateTime.utc(2026),
        ),
      ),
      throwsStateError,
    );
    expect(outside.readAsStringSync(), 'keep outside');
  });

  test('link store refuses a symlinked instance root', () {
    if (Platform.isWindows) return;
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-transfer-link-root-',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    final Directory real = Directory(p.join(temporary.path, 'real'))
      ..createSync();
    final Link redirected = Link(p.join(temporary.path, 'redirected'))
      ..createSync(real.path);
    const PterodactylTransferLinkStore store = PterodactylTransferLinkStore();

    expect(() => store.load(redirected.path), throwsStateError);
    expect(
      File(
        p.join(real.path, PterodactylTransferLinkStore.fileName),
      ).existsSync(),
      isFalse,
    );
  });

  test('link store refuses a symlinked instance parent', () {
    if (Platform.isWindows) return;
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-transfer-link-parent-',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    final Directory realParent = Directory(
      p.join(temporary.path, 'real-parent'),
    )..createSync();
    Directory(p.join(realParent.path, 'instance')).createSync();
    final Link redirectedParent = Link(
      p.join(temporary.path, 'redirected-parent'),
    )..createSync(realParent.path);
    const PterodactylTransferLinkStore store = PterodactylTransferLinkStore();

    expect(
      () => store.load(p.join(redirectedParent.path, 'instance')),
      throwsStateError,
    );
  });

  group('transfer service', () {
    late Directory temporary;
    late _FakeLocalGateway local;
    late _FakeRemoteGateway remote;
    late PterodactylTransferService service;
    final DateTime clock = DateTime.utc(2026, 8, 14, 20, 30);

    PterodactylTransferService createService({
      Duration remoteReadyTimeout = const Duration(milliseconds: 10),
      List<Duration>? observedDelays,
      Future<void> Function(Directory directory)? temporaryDirectoryDeleter,
      Stream<Object?> Function()? interruptSignals,
    }) => PterodactylTransferService.withGateways(
      metadataDirectoryPath: p.join(temporary.path, '.multiplexor'),
      remoteGateway: remote,
      localInstances: local,
      clock: () => clock,
      remoteReadyTimeout: remoteReadyTimeout,
      delay: (Duration duration) async {
        observedDelays?.add(duration);
      },
      temporaryDirectoryDeleter: temporaryDirectoryDeleter,
      interruptSignals: interruptSignals ?? () => const Stream<Object?>.empty(),
    );

    setUp(() {
      temporary = Directory.systemTemp.createTempSync(
        'multiplexor-transfer-service-',
      );
      local = _FakeLocalGateway(p.join(temporary.path, 'local'));
      remote = _FakeRemoteGateway(p.join(temporary.path, 'remote'));
      service = createService();
    });

    tearDown(() {
      PterodactylTransferService.releaseTempSession(
        p.join(temporary.path, '.multiplexor'),
      );
      temporary.deleteSync(recursive: true);
    });

    test('pull imports a stopped Remote into a new linked Local', () async {
      _write(remote.folder.path, 'server.jar', 'jar');
      _write(remote.folder.path, 'world/level.dat', 'world');
      Directory(
        p.join(remote.folder.path, 'plugins', 'empty', 'nested'),
      ).createSync(recursive: true);
      remote.target = _target(launchJar: 'server.jar');

      final PterodactylTransferPlan plan = await service.planPull(
        profileId: 'panel',
        serverIdentifier: 'abc123',
        localInstanceName: 'pulled',
      );
      final PterodactylTransferResult result = await service.pull(
        profileId: 'panel',
        serverIdentifier: 'abc123',
        localInstanceName: 'pulled',
        expectedPlanToken: plan.confirmationToken,
      );

      expect(
        File(p.join(result.localInstance.path, 'server.jar')).existsSync(),
        isTrue,
      );
      expect(
        File(
          p.join(result.localInstance.path, 'world', 'level.dat'),
        ).readAsStringSync(),
        'world',
      );
      expect(
        Directory(
          p.join(result.localInstance.path, 'plugins', 'empty', 'nested'),
        ).existsSync(),
        isTrue,
      );
      expect(
        plan.changes.any(
          (PterodactylTransferChange change) =>
              change.entryKind == PterodactylTransferEntryKind.directory &&
              change.path == 'plugins/empty/nested',
        ),
        isTrue,
      );
      expect(
        File(
          p.join(result.localInstance.path, '.server-source'),
        ).readAsStringSync(),
        contains('jar_rel=server.jar'),
      );
      expect(
        File(
          p.join(result.localInstance.path, '.server-source'),
        ).readAsStringSync(),
        contains('isolated=true'),
      );
      expect(result.link.serverIdentifier, 'abc123');
      expect(result.linkPersisted, isTrue);
      expect(await service.linkForLocalInstance('pulled'), isNotNull);
      expect(
        File(p.join(result.localInstance.path, 'eula.txt')).existsSync(),
        isFalse,
      );
      expect(remote.stopCount, 0);
      expect(remote.startCount, 0);
    });

    test('pull preserves isolation and infers a safe Forge argsfile', () async {
      final String argsFileName = Platform.isWindows
          ? 'win_args.txt'
          : 'unix_args.txt';
      final String argsFilePath =
          'libraries/net/minecraftforge/forge/$argsFileName';
      _write(remote.folder.path, argsFilePath, '--launchTarget forge_server');
      _write(remote.folder.path, 'world/level.dat', 'world');
      remote.target = _target(launchArgsFile: argsFilePath);

      final PterodactylTransferPlan plan = await service.planPull(
        profileId: 'panel',
        serverIdentifier: 'abc123',
        localInstanceName: 'forge-pull',
      );
      final PterodactylTransferResult result = await service.pull(
        profileId: 'panel',
        serverIdentifier: 'abc123',
        localInstanceName: 'forge-pull',
        expectedPlanToken: plan.confirmationToken,
      );

      final String metadata = File(
        p.join(result.localInstance.path, '.server-source'),
      ).readAsStringSync();
      expect(metadata, contains('isolated=true'));
      expect(metadata, contains('launch=argsfile'));
      expect(metadata, contains('args_file_rel=$argsFilePath'));
      expect(result.warnings, isEmpty);
    });

    test('pull refuses a live Remote without creating Local state', () async {
      remote.currentState = PterodactylTransferRemoteState.running;
      _write(remote.folder.path, 'server.jar', 'jar');

      await expectLater(
        service.planPull(
          profileId: 'panel',
          serverIdentifier: 'abc123',
          localInstanceName: 'unsafe',
        ),
        throwsA(isA<StateError>()),
      );

      expect(local.instances, isEmpty);
      expect(remote.stopCount, 0);
    });

    test(
      'update push preserves Remote-only files and restores runtime',
      () async {
        StorageSettings(
          p.join(temporary.path, '.multiplexor'),
        ).saveKeepDownloads(true);
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(instance.path, 'plugins/example.jar', 'plugin');
        _write(instance.path, '.server-source', 'type=custom');
        _write(instance.path, 'logs/latest.log', 'local log');
        _write(remote.folder.path, 'server.properties', 'old');
        _write(remote.folder.path, 'remote-only.txt', 'preserve');
        _write(remote.folder.path, 'logs/latest.log', 'remote log');
        remote.currentState = PterodactylTransferRemoteState.running;
        remote.onStop = () {
          _write(remote.folder.path, 'shutdown-created.dat', 'flushed');
        };

        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );
        final PterodactylTransferResult result = await service.push(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
          expectedPlanToken: plan.confirmationToken,
        );

        expect(
          File(
            p.join(remote.folder.path, 'server.properties'),
          ).readAsStringSync(),
          'new',
        );
        expect(
          File(
            p.join(remote.folder.path, 'remote-only.txt'),
          ).readAsStringSync(),
          'preserve',
        );
        expect(
          File(
            p.join(remote.folder.path, 'logs/latest.log'),
          ).readAsStringSync(),
          'remote log',
        );
        expect(
          File(p.join(remote.folder.path, '.server-source')).existsSync(),
          isFalse,
        );
        expect(remote.stopCount, 1);
        expect(remote.startCount, 1);
        expect(result.remoteRestarted, isTrue);
        expect(result.linkPersisted, isFalse);
        expect(result.backupPath, isNotNull);
        expect(
          File(
            p.join(result.backupPath!, 'server.properties'),
          ).readAsStringSync(),
          'old',
        );
        expect(
          File(p.join(result.backupPath!, 'shutdown-created.dat')).existsSync(),
          isTrue,
        );
        final Map<String, Object?> recovery = _json(
          result.recoveryManifestPath!,
        );
        expect(recovery['status'], 'completed');
      },
    );

    test(
      'mirror aborts when stopping exposes a new deletion candidate',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        _write(remote.folder.path, 'old.txt', 'delete');
        remote.currentState = PterodactylTransferRemoteState.running;
        remote.onStop = () {
          _write(remote.folder.path, 'new-after-preview.txt', 'new');
        };

        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
          mode: PterodactylTransferMode.mirror,
        );
        await expectLater(
          service.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            mode: PterodactylTransferMode.mirror,
            expectedPlanToken: plan.confirmationToken,
          ),
          throwsA(isA<StateError>()),
        );

        expect(
          File(p.join(remote.folder.path, 'old.txt')).existsSync(),
          isTrue,
        );
        expect(remote.stopCount, 1);
        expect(remote.startCount, 1);
        expect(
          Directory(
            p.join(
              temporary.path,
              '.multiplexor',
              'pterodactyl-transfers',
              'backups',
            ),
          ).existsSync(),
          isFalse,
        );
      },
    );

    test(
      'failed upload rolls back backup and restores prior runtime',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        remote.currentState = PterodactylTransferRemoteState.running;
        remote.failApplyAfterMutation = true;

        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );
        await expectLater(
          service.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            expectedPlanToken: plan.confirmationToken,
          ),
          throwsA(isA<StateError>()),
        );

        expect(
          File(
            p.join(remote.folder.path, 'server.properties'),
          ).readAsStringSync(),
          'old',
        );
        expect(remote.stopCount, 1);
        expect(remote.startCount, 1);
        final List<File> manifests =
            Directory(
                  p.join(
                    temporary.path,
                    '.multiplexor',
                    'pterodactyl-transfers',
                  ),
                )
                .listSync(recursive: true)
                .whereType<File>()
                .where((File file) => p.basename(file.path) == 'recovery.json')
                .toList(growable: false);
        expect(manifests, hasLength(1));
        expect(_json(manifests.single.path)['status'], 'rolled_back');
      },
    );

    group('Push backup retention', () {
      Future<PterodactylTransferResult> pushChangedProperties(
        PterodactylTransferService transfers,
      ) async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        final PterodactylTransferPlan plan = await transfers.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );
        return transfers.push(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
          expectedPlanToken: plan.confirmationToken,
        );
      }

      test(
        'successful push removes its backup when downloads are not kept',
        () async {
          final PterodactylTransferResult result = await pushChangedProperties(
            service,
          );

          expect(
            File(
              p.join(remote.folder.path, 'server.properties'),
            ).readAsStringSync(),
            'new',
          );
          expect(result.backupPath, isNull);
          expect(result.recoveryManifestPath, isNull);
          expect(_backupRoots(temporary.path), isEmpty);
          expect(
            result.warnings.where(
              (String warning) => warning.contains('backup cleanup failed'),
            ),
            isEmpty,
          );
        },
      );

      test(
        'successful push keeps its backup when downloads are kept',
        () async {
          StorageSettings(
            p.join(temporary.path, '.multiplexor'),
          ).saveKeepDownloads(true);

          final PterodactylTransferResult result = await pushChangedProperties(
            service,
          );

          expect(result.backupPath, isNotNull);
          expect(
            File(
              p.join(result.backupPath!, 'server.properties'),
            ).readAsStringSync(),
            'old',
          );
          expect(_json(result.recoveryManifestPath!)['status'], 'completed');
          expect(_backupRoots(temporary.path), hasLength(1));
        },
      );

      test(
        'failed push keeps its backup when downloads are not kept',
        () async {
          remote.failApplyAfterMutation = true;

          await expectLater(pushChangedProperties(service), throwsStateError);

          final List<Directory> roots = _backupRoots(temporary.path);
          expect(roots, hasLength(1));
          expect(
            File(
              p.join(roots.single.path, 'files', 'server.properties'),
            ).readAsStringSync(),
            'old',
          );
          expect(_latestRecoveryStatus(temporary.path), 'rolled_back');
        },
      );

      test(
        'backup removal failure warns without failing a committed push',
        () async {
          final String backups = p.join(
            temporary.path,
            '.multiplexor',
            'pterodactyl-transfers',
            'backups',
          );
          final PterodactylTransferService transfers = createService(
            temporaryDirectoryDeleter: (Directory directory) async {
              if (p.isWithin(backups, directory.path)) {
                throw FileSystemException(
                  'Directory not empty',
                  directory.path,
                );
              }
              await directory.delete(recursive: true);
            },
          );

          final PterodactylTransferResult result = await pushChangedProperties(
            transfers,
          );

          expect(
            File(
              p.join(remote.folder.path, 'server.properties'),
            ).readAsStringSync(),
            'new',
          );
          expect(result.backupPath, isNull);
          expect(result.recoveryManifestPath, isNull);
          expect(
            result.warnings,
            contains(contains('Remote backup cleanup failed')),
          );
          expect(_backupRoots(temporary.path), hasLength(1));
        },
      );
    });

    test('no-op push does not stop or create a backup', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'same');
      _write(remote.folder.path, 'server.properties', 'same');
      Directory(
        p.join(instance.path, 'empty', 'nested'),
      ).createSync(recursive: true);
      Directory(
        p.join(remote.folder.path, 'empty', 'nested'),
      ).createSync(recursive: true);
      remote.currentState = PterodactylTransferRemoteState.running;

      final PterodactylTransferPlan plan = await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
      );
      expect(plan.isNoop, isTrue);
      final PterodactylTransferResult result = await service.push(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
        expectedPlanToken: plan.confirmationToken,
      );

      expect(result.backupPath, isNull);
      expect(remote.stopCount, 0);
      expect(remote.startCount, 0);
    });

    test(
      'no-op approval cannot authorize a newly missing Remote file',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'same');
        _write(remote.folder.path, 'server.properties', 'same');
        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );
        expect(plan.isNoop, isTrue);
        File(p.join(remote.folder.path, 'server.properties')).deleteSync();

        await expectLater(
          service.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            expectedPlanToken: plan.confirmationToken,
          ),
          throwsStateError,
        );

        expect(remote.applyCount, 0);
        expect(remote.stopCount, 0);
        expect(
          File(p.join(remote.folder.path, 'server.properties')).existsSync(),
          isFalse,
        );
      },
    );

    test('update push applies an empty-directory-only delta', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'same');
      _write(remote.folder.path, 'server.properties', 'same');
      Directory(
        p.join(instance.path, 'plugins', 'empty', 'nested'),
      ).createSync(recursive: true);

      final PterodactylTransferPlan plan = await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
      );
      expect(plan.isNoop, isFalse);
      expect(
        plan.changes.any(
          (PterodactylTransferChange change) =>
              change.entryKind == PterodactylTransferEntryKind.directory,
        ),
        isTrue,
      );
      await service.push(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
        expectedPlanToken: plan.confirmationToken,
      );

      expect(
        Directory(
          p.join(remote.folder.path, 'plugins', 'empty', 'nested'),
        ).existsSync(),
        isTrue,
      );
      expect(remote.applyCount, 1);
    });

    test('mirror push removes a remote-only empty directory tree', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'same');
      _write(remote.folder.path, 'server.properties', 'same');
      Directory(
        p.join(remote.folder.path, 'orphan', 'empty', 'nested'),
      ).createSync(recursive: true);

      final PterodactylTransferPlan plan = await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
        mode: PterodactylTransferMode.mirror,
      );
      expect(plan.isNoop, isFalse);
      expect(
        plan.changes.any(
          (PterodactylTransferChange change) =>
              change.entryKind == PterodactylTransferEntryKind.directory &&
              change.kind == PterodactylTransferChangeKind.delete,
        ),
        isTrue,
      );
      await service.push(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
        mode: PterodactylTransferMode.mirror,
        expectedPlanToken: plan.confirmationToken,
      );

      expect(
        Directory(p.join(remote.folder.path, 'orphan')).existsSync(),
        isFalse,
      );
      expect(remote.applyCount, 1);
    });

    test(
      'missing empty directory after apply fails verification and rolls back',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'same');
        _write(remote.folder.path, 'server.properties', 'same');
        final Directory required = Directory(
          p.join(instance.path, 'plugins', 'required-empty'),
        )..createSync(recursive: true);
        remote.onSnapshot = (int count) async {
          if (count == 5) {
            final Directory uploaded = Directory(
              p.join(remote.folder.path, 'plugins', 'required-empty'),
            );
            if (uploaded.existsSync()) uploaded.deleteSync(recursive: true);
          }
        };

        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );
        expect(required.existsSync(), isTrue);
        await expectLater(
          service.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            expectedPlanToken: plan.confirmationToken,
          ),
          throwsStateError,
        );

        expect(remote.restoreCount, 1);
        expect(
          Directory(p.join(remote.folder.path, 'plugins')).existsSync(),
          isFalse,
        );
        expect(_latestRecoveryStatus(temporary.path), 'rolled_back');
      },
    );

    test(
      'same-target Push refreshes an existing link without relink',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        const PterodactylTransferLinkStore store =
            PterodactylTransferLinkStore();
        final DateTime old = DateTime.utc(2025);
        store.save(
          instance.path,
          PterodactylRemoteLink(
            profileId: 'panel',
            serverIdentifier: 'abc123',
            serverUuid: 'uuid-abc123',
            serverName: 'Survival',
            localInstanceName: 'local',
            localConsumer: 'plugin',
            linkedAt: old,
            lastTransferredAt: old,
          ),
        );

        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
        );
        final PterodactylTransferResult result = await service.push(
          localInstanceName: 'local',
          expectedPlanToken: plan.confirmationToken,
        );

        expect(result.linkPersisted, isTrue);
        expect(result.link.linkedAt, old);
        expect(result.link.lastTransferredAt, clock);
      },
    );

    test(
      'Create & Push waits for offline target and never starts it',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'egg default');
        remote.installStatuses.addAll(<String?>['installing', null]);

        final PterodactylTransferPlan plan = await service.planNewPush(
          localInstanceName: 'local',
          profileId: 'panel',
          proposedServerName: 'New Survival',
        );
        final PterodactylTransferResult result = await service.pushNew(
          plan: plan,
          createdServerIdentifier: 'abc123',
          relink: false,
        );

        expect(
          File(
            p.join(remote.folder.path, 'server.properties'),
          ).readAsStringSync(),
          'new',
        );
        expect(result.remoteRestarted, isFalse);
        expect(result.linkPersisted, isFalse);
        expect(remote.stopCount, 0);
        expect(remote.startCount, 0);
      },
    );

    test('Create & Push rejects Local changes during install wait', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'confirmed');
      _write(remote.folder.path, 'server.properties', 'egg default');
      remote.installStatuses.addAll(<String?>['installing', null]);
      remote.onResolveTarget = (int count) {
        if (count == 1) {
          _write(instance.path, 'server.properties', 'changed during install');
        }
      };
      final PterodactylTransferPlan plan = await service.planNewPush(
        localInstanceName: 'local',
        profileId: 'panel',
        proposedServerName: 'New Survival',
      );

      await expectLater(
        service.pushNew(
          plan: plan,
          createdServerIdentifier: 'abc123',
          relink: false,
        ),
        throwsStateError,
      );

      expect(remote.applyCount, 0);
      expect(remote.startCount, 0);
      expect(
        File(
          p.join(remote.folder.path, 'server.properties'),
        ).readAsStringSync(),
        'egg default',
      );
    });

    test(
      'postcondition repair persists link and accepts already-running target',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        remote.currentState = PterodactylTransferRemoteState.running;
        final PterodactylTransferPlan plan = await service.planNewPush(
          localInstanceName: 'local',
          profileId: 'panel',
          proposedServerName: 'Survival',
        );

        final PterodactylTransferResult result = await service
            .repairNewPushPostconditions(
              plan: plan,
              createdServerIdentifier: 'abc123',
              relink: true,
              startAfter: true,
            );

        expect(result.linkPersisted, isTrue);
        expect(result.remoteRestarted, isTrue);
        expect(result.link.serverUuid, 'uuid-abc123');
        expect(remote.startCount, 0);
        expect(remote.snapshotCount, 0);
        expect(remote.applyCount, 0);
        expect(
          const PterodactylTransferLinkStore().load(instance.path)!.serverUuid,
          'uuid-abc123',
        );
      },
    );

    test('postcondition repair retries a previously failed start', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      final PterodactylTransferPlan plan = await service.planNewPush(
        localInstanceName: 'local',
        profileId: 'panel',
        proposedServerName: 'Survival',
      );

      final PterodactylTransferResult result = await service
          .repairNewPushPostconditions(
            plan: plan,
            createdServerIdentifier: 'abc123',
            relink: false,
            startAfter: true,
          );

      expect(result.linkPersisted, isFalse);
      expect(result.remoteRestarted, isTrue);
      expect(remote.startCount, 1);
      expect(remote.currentState, PterodactylTransferRemoteState.running);
      expect(remote.snapshotCount, 0);
      expect(remote.applyCount, 0);
    });

    test(
      'postcondition start accepts delayed offline to starting transition',
      () async {
        final List<Duration> observedDelays = <Duration>[];
        service = createService(
          remoteReadyTimeout: const Duration(seconds: 3),
          observedDelays: observedDelays,
        );
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        final PterodactylTransferPlan plan = await service.planNewPush(
          localInstanceName: 'local',
          profileId: 'panel',
          proposedServerName: 'Survival',
        );
        remote.statesAfterStart.addAll(<PterodactylTransferRemoteState>[
          PterodactylTransferRemoteState.offline,
          PterodactylTransferRemoteState.offline,
          PterodactylTransferRemoteState.starting,
          PterodactylTransferRemoteState.running,
        ]);

        final PterodactylTransferResult result = await service
            .repairNewPushPostconditions(
              plan: plan,
              createdServerIdentifier: 'abc123',
              relink: false,
              startAfter: true,
            );

        expect(result.remoteRestarted, isTrue);
        expect(result.warnings, isEmpty);
        expect(remote.startCount, 1);
        expect(remote.stateCountAfterStart, 4);
        expect(observedDelays, hasLength(3));
        expect(observedDelays, everyElement(const Duration(milliseconds: 500)));
      },
    );

    test('postcondition start fails promptly after a real crash', () async {
      final List<Duration> observedDelays = <Duration>[];
      service = createService(
        remoteReadyTimeout: const Duration(seconds: 30),
        observedDelays: observedDelays,
      );
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      final PterodactylTransferPlan plan = await service.planNewPush(
        localInstanceName: 'local',
        profileId: 'panel',
        proposedServerName: 'Survival',
      );
      remote.statesAfterStart.addAll(<PterodactylTransferRemoteState>[
        PterodactylTransferRemoteState.starting,
        PterodactylTransferRemoteState.offline,
        PterodactylTransferRemoteState.running,
      ]);

      final PterodactylTransferResult result = await service
          .repairNewPushPostconditions(
            plan: plan,
            createdServerIdentifier: 'abc123',
            relink: false,
            startAfter: true,
          );

      expect(result.remoteRestarted, isFalse);
      expect(
        result.warnings,
        contains(contains('returned offline after reporting starting')),
      );
      expect(remote.startCount, 1);
      expect(remote.stateCountAfterStart, 2);
      expect(observedDelays, <Duration>[const Duration(milliseconds: 500)]);
      expect(remote.statesAfterStart, <PterodactylTransferRemoteState>[
        PterodactylTransferRemoteState.running,
      ]);
    });

    test('postcondition start bounds a permanently offline target', () async {
      final List<Duration> observedDelays = <Duration>[];
      service = createService(
        remoteReadyTimeout: const Duration(seconds: 30),
        observedDelays: observedDelays,
      );
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      final PterodactylTransferPlan plan = await service.planNewPush(
        localInstanceName: 'local',
        profileId: 'panel',
        proposedServerName: 'Survival',
      );
      remote.statesAfterStart.add(PterodactylTransferRemoteState.offline);

      final PterodactylTransferResult result = await service
          .repairNewPushPostconditions(
            plan: plan,
            createdServerIdentifier: 'abc123',
            relink: false,
            startAfter: true,
          );

      expect(result.remoteRestarted, isFalse);
      expect(result.warnings, contains(contains('last state: offline')));
      expect(remote.startCount, 1);
      expect(remote.stateCountAfterStart, 21);
      expect(observedDelays, hasLength(20));
      expect(observedDelays, everyElement(const Duration(milliseconds: 500)));
    });

    test('mirror preserves excluded Remote runtime files', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      _write(remote.folder.path, 'server.properties', 'old');
      _write(remote.folder.path, 'logs/latest.log', 'log');
      _write(remote.folder.path, 'crash-reports/crash.txt', 'crash');
      _write(remote.folder.path, 'world/session.lock', 'lock');
      _write(remote.folder.path, '.multiplexor-transfer/recovery.tmp', 'temp');
      _write(
        remote.folder.path,
        'world/.multiplexor-transfer/recovery.tmp',
        'nested temp',
      );
      _write(
        remote.folder.path,
        'world/.level.dat.multiplexor-a1-stage.part',
        'partial write',
      );
      _write(remote.folder.path, '.multiplexor-remote.json', 'metadata');

      final PterodactylTransferPlan plan = await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
        mode: PterodactylTransferMode.mirror,
      );
      await service.push(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
        mode: PterodactylTransferMode.mirror,
        expectedPlanToken: plan.confirmationToken,
      );

      for (final String path in <String>[
        'logs/latest.log',
        'crash-reports/crash.txt',
        'world/session.lock',
        '.multiplexor-transfer/recovery.tmp',
        'world/.multiplexor-transfer/recovery.tmp',
        'world/.level.dat.multiplexor-a1-stage.part',
        '.multiplexor-remote.json',
      ]) {
        expect(File(p.join(remote.folder.path, path)).existsSync(), isTrue);
      }
    });

    test(
      'Push waits for synchronous apply and verification before restart',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        remote.currentState = PterodactylTransferRemoteState.running;
        remote.applyGate = Completer<void>();
        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );

        bool completed = false;
        // Backup preparation can exceed the old 200 ms polling budget on CI.
        remote.onSnapshot = (int _) =>
            Future<void>.delayed(const Duration(milliseconds: 600));
        final Future<PterodactylTransferResult> push = service
            .push(
              localInstanceName: 'local',
              profileId: 'panel',
              serverIdentifier: 'abc123',
              expectedPlanToken: plan.confirmationToken,
            )
            .whenComplete(() => completed = true);
        late PterodactylTransferResult result;
        try {
          await _waitForApply(remote, push);
          expect(completed, isFalse);
          expect(remote.startCount, 0);
        } finally {
          remote.applyGate!.complete();
          result = await push;
        }
        expect(result.remoteRestarted, isTrue);
        expect(remote.startCount, 1);
      },
    );

    test(
      'failed post-upload verification rolls back and stays stopped',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        remote.corruptAfterApply = true;
        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );

        await expectLater(
          service.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            expectedPlanToken: plan.confirmationToken,
          ),
          throwsStateError,
        );

        expect(remote.restoreCount, 1);
        expect(remote.startCount, 0);
        expect(remote.currentState, PterodactylTransferRemoteState.offline);
        expect(
          File(
            p.join(remote.folder.path, 'server.properties'),
          ).readAsStringSync(),
          'old',
        );
        expect(_latestRecoveryStatus(temporary.path), 'rolled_back');
      },
    );

    test(
      'Remote start after final verification aborts commit and rolls back',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        remote.onSnapshot = (int count) async {
          if (count == 5) {
            remote.currentState = PterodactylTransferRemoteState.running;
          }
        };
        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );

        await expectLater(
          service.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            expectedPlanToken: plan.confirmationToken,
          ),
          throwsStateError,
        );

        expect(remote.stopCount, 1);
        expect(remote.restoreCount, 1);
        expect(remote.currentState, PterodactylTransferRemoteState.offline);
        expect(
          File(
            p.join(remote.folder.path, 'server.properties'),
          ).readAsStringSync(),
          'old',
        );
        expect(_latestRecoveryStatus(temporary.path), 'rolled_back');
      },
    );

    test('Remote UUID change after verification is never committed', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      _write(remote.folder.path, 'server.properties', 'old');
      remote.onSnapshot = (int count) async {
        if (count == 5) remote.target = _target(uuid: 'replacement-uuid');
      };
      final PterodactylTransferPlan plan = await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
      );

      await expectLater(
        service.push(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
          expectedPlanToken: plan.confirmationToken,
        ),
        throwsA(
          isA<StateError>().having(
            (StateError error) => '$error',
            'message',
            contains('rollback verification also failed'),
          ),
        ),
      );

      expect(remote.restoreCount, 0);
      expect(_latestRecoveryStatus(temporary.path), 'rollback_failed');
    });

    test(
      'rollback stops a target that starts during verification and recaptures',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        remote.failApplyAfterMutation = true;
        remote.onSnapshot = (int count) async {
          if (count == 5) {
            remote.currentState = PterodactylTransferRemoteState.running;
          }
        };
        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );

        await expectLater(
          service.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            expectedPlanToken: plan.confirmationToken,
          ),
          throwsStateError,
        );

        expect(remote.stopCount, 1);
        expect(remote.restoreCount, 1);
        expect(remote.snapshotCount, 6);
        expect(remote.currentState, PterodactylTransferRemoteState.offline);
        expect(_latestRecoveryStatus(temporary.path), 'rolled_back');
      },
    );

    test(
      'failed rollback verification leaves Remote stopped and recoverable',
      () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        remote.corruptAfterApply = true;
        remote.failRollbackVerification = true;
        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );

        await expectLater(
          service.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            expectedPlanToken: plan.confirmationToken,
          ),
          throwsA(
            isA<StateError>().having(
              (StateError error) => '$error',
              'message',
              contains('rollback verification also failed'),
            ),
          ),
        );

        expect(remote.startCount, 0);
        expect(remote.currentState, PterodactylTransferRemoteState.offline);
        expect(_latestRecoveryStatus(temporary.path), 'rollback_failed');
      },
    );

    test('concurrent Push is rejected before a second mutation', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      _write(remote.folder.path, 'server.properties', 'old');
      remote.applyGate = Completer<void>();
      final PterodactylTransferPlan plan = await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
      );
      final Future<PterodactylTransferResult> first = service.push(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
        expectedPlanToken: plan.confirmationToken,
      );
      try {
        await _waitForApply(remote, first);
        await expectLater(
          service.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            expectedPlanToken: plan.confirmationToken,
          ),
          throwsA(isA<StateError>()),
        );
        expect(remote.applyCount, 1);
      } finally {
        remote.applyGate!.complete();
        await first;
      }
    });

    test('Remote state change after snapshot aborts before apply', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      _write(remote.folder.path, 'server.properties', 'old');
      final PterodactylTransferPlan plan = await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
      );
      remote.onSnapshot = (int count) async {
        if (count == 4) {
          remote.currentState = PterodactylTransferRemoteState.running;
        }
      };

      await expectLater(
        service.push(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
          expectedPlanToken: plan.confirmationToken,
        ),
        throwsStateError,
      );

      expect(remote.applyCount, 0);
      expect(
        File(
          p.join(remote.folder.path, 'server.properties'),
        ).readAsStringSync(),
        'old',
      );
    });

    test(
      'confirmation is bound to the exact Local consumer and path',
      () async {
        final PterodactylLocalInstance plugin = local.seed('local');
        final PterodactylLocalInstance fabric = local.seed(
          'local',
          consumer: 'fabric',
        );
        _write(plugin.path, 'server.properties', 'new');
        _write(fabric.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        final PterodactylTransferPlan plan = await service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        );
        local.activeConsumer = 'fabric';

        await expectLater(
          service.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            expectedPlanToken: plan.confirmationToken,
          ),
          throwsStateError,
        );
        expect(remote.applyCount, 0);
        expect(plan.localConsumer, 'plugin');
        expect(
          plan.localInstancePath,
          Directory(plugin.path).resolveSymbolicLinksSync(),
        );
      },
    );

    test('implicit linked Push enforces the saved immutable UUID', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      const PterodactylTransferLinkStore store = PterodactylTransferLinkStore();
      final DateTime linkedAt = DateTime.utc(2025);
      store.save(
        instance.path,
        PterodactylRemoteLink(
          profileId: 'panel',
          serverIdentifier: 'abc123',
          serverUuid: 'replaced-server-uuid',
          serverName: 'Old Survival',
          localInstanceName: 'local',
          localConsumer: 'plugin',
          linkedAt: linkedAt,
          lastTransferredAt: linkedAt,
        ),
      );

      await expectLater(
        service.planPush(localInstanceName: 'local'),
        throwsA(
          isA<StateError>().having(
            (StateError error) => '$error',
            'message',
            contains('saved Remote UUID'),
          ),
        ),
      );
      expect(remote.snapshotCount, 0);
    });

    test('unstable install and maintenance targets are rejected', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      remote.target = _target(installStatus: 'restoring_backup');
      await expectLater(
        service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        ),
        throwsStateError,
      );
      remote.target = _target(nodeUnderMaintenance: true);
      await expectLater(
        service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        ),
        throwsStateError,
      );
      expect(remote.snapshotCount, 0);
    });

    test('external protected metadata launch links are rejected', () async {
      if (Platform.isWindows) return;
      final File secret = File(
        p.join(
          temporary.path,
          '.multiplexor',
          'pterodactyl-smb',
          'keys',
          'stolen.jar',
        ),
      );
      secret.parent.createSync(recursive: true);
      secret.writeAsStringSync('private key material');
      final PterodactylLocalInstance instance = local.seed('local');
      Link(p.join(instance.path, 'server.jar')).createSync(secret.path);

      await expectLater(
        service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'abc123',
        ),
        throwsStateError,
      );
      expect(remote.snapshotCount, 0);
    });

    test(
      'external launch links through a harmless-looking parent are rejected',
      () async {
        if (Platform.isWindows) return;
        final File secret = File(
          p.join(
            temporary.path,
            '.multiplexor',
            'pterodactyl-smb',
            'keys',
            'stolen.jar',
          ),
        );
        secret.parent.createSync(recursive: true);
        secret.writeAsStringSync('private key material');
        final Link disguisedParent = Link(
          p.join(temporary.path, 'apparently-safe-jars'),
        )..createSync(secret.parent.path);
        final String disguisedTarget = p.join(
          disguisedParent.path,
          'stolen.jar',
        );
        final PterodactylLocalInstance instance = local.seed('local');
        Link(p.join(instance.path, 'server.jar')).createSync(disguisedTarget);

        await expectLater(
          service.planPush(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
          ),
          throwsStateError,
        );
        expect(remote.snapshotCount, 0);
      },
    );

    test('post-commit link failure does not roll Remote back', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      _write(remote.folder.path, 'server.properties', 'old');
      remote.onSnapshot = (int count) async {
        if (count == 5) {
          Directory(
            p.join(instance.path, PterodactylTransferLinkStore.fileName),
          ).createSync();
        }
      };
      final PterodactylTransferPlan plan = await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
      );

      final PterodactylTransferResult result = await service.push(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
        expectedPlanToken: plan.confirmationToken,
        relink: true,
      );

      expect(result.linkPersisted, isFalse);
      expect(result.warnings.join(' '), contains('link could not be saved'));
      expect(remote.restoreCount, 0);
      expect(
        File(
          p.join(remote.folder.path, 'server.properties'),
        ).readAsStringSync(),
        'new',
      );
    });

    Future<PterodactylTransferResult> pushLocal(
      PterodactylTransferService transfers, {
      String serverIdentifier = 'abc123',
    }) async {
      final PterodactylTransferPlan plan = await transfers.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: serverIdentifier,
      );
      return transfers.push(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: serverIdentifier,
        expectedPlanToken: plan.confirmationToken,
      );
    }

    String remoteText(String relative) => File(
      p.joinAll(<String>[remote.folder.path, ...p.posix.split(relative)]),
    ).readAsStringSync();

    test('server selectors may contain any printable name', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      _write(remote.folder.path, 'server.properties', 'old');

      final PterodactylTransferPlan plan = await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'Survival / Main',
      );

      expect(plan.serverIdentifier, 'abc123');
      await expectLater(
        service.planPush(
          localInstanceName: 'local',
          profileId: 'panel',
          serverIdentifier: 'bad\nname',
        ),
        throwsArgumentError,
      );
    });

    test('update push deletes the older jar a new jar replaces', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'plugins/Foo-1.1.jar', 'new jar');
      _write(remote.folder.path, 'plugins/Foo-1.0.jar', 'old jar');
      _write(remote.folder.path, 'plugins/Other-1.0.jar', 'other');

      final PterodactylTransferPlan plan = await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
      );
      expect(plan.deleteCount, 1);
      expect(
        plan.warnings,
        contains(allOf(contains('plugins/Foo-1.0.jar'), contains('Foo-1.1'))),
      );
      await service.push(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
        expectedPlanToken: plan.confirmationToken,
      );

      expect(remote.appliedDeletes, <String>['plugins/Foo-1.0.jar']);
      expect(
        File(p.join(remote.folder.path, 'plugins/Foo-1.0.jar')).existsSync(),
        isFalse,
      );
      expect(remoteText('plugins/Foo-1.1.jar'), 'new jar');
      expect(remoteText('plugins/Other-1.0.jar'), 'other');
    });

    test('a push that fails before upload removes its unused backup', () async {
      StorageSettings(
        p.join(temporary.path, '.multiplexor'),
      ).saveKeepDownloads(true);
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      _write(remote.folder.path, 'server.properties', 'old');
      remote.onSnapshot = (int count) async {
        if (count == 3) _write(instance.path, 'server.properties', 'newer');
      };

      await expectLater(pushLocal(service), throwsStateError);

      expect(remote.applyCount, 0);
      expect(_backupRoots(temporary.path), isEmpty);
    });

    test('a push that fails after upload names the kept backup', () async {
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');
      _write(remote.folder.path, 'server.properties', 'old');
      remote.failApplyAfterMutation = true;

      final Object failure = await pushLocal(service).then<Object>(
        (_) => fail('push succeeded'),
        onError: (Object error) => error,
      );

      final Directory backup = _backupRoots(temporary.path).single;
      expect('$failure', contains(p.basename(backup.path)));
      expect('$failure', contains('restore point'));
      expect('$failure', contains('simulated synchronous upload failure'));
    });

    group('interrupted pushes', () {
      late StreamController<Object?> interrupts;
      late PterodactylTransferService transfers;

      setUp(() {
        interrupts = StreamController<Object?>.broadcast();
        transfers = createService(interruptSignals: () => interrupts.stream);
      });

      tearDown(() => interrupts.close());

      String backupsPath() => p.join(
        temporary.path,
        '.multiplexor',
        'pterodactyl-transfers',
        'backups',
      );

      void copyTree(String from, String to) {
        for (final FileSystemEntity entity in Directory(
          from,
        ).listSync(recursive: true)) {
          final String target = p.join(to, p.relative(entity.path, from: from));
          if (entity is Directory) {
            Directory(target).createSync(recursive: true);
          } else if (entity is File) {
            File(target).parent.createSync(recursive: true);
            entity.copySync(target);
          }
        }
      }

      // Captures the backup and manifest as they stand while files upload,
      // then lets the push finish. Restoring that capture afterwards leaves
      // the same evidence a killed process would.
      Future<void> freezeDuringUpload(
        Future<PterodactylTransferResult> Function() start,
      ) async {
        remote.applyGate = Completer<void>();
        final Future<PterodactylTransferResult> push = start();
        await _waitForApply(remote, push);
        final Directory frozen = Directory(
          p.join(temporary.path, 'frozen-backups'),
        );
        copyTree(backupsPath(), frozen.path);
        remote.applyGate!.complete();
        remote.applyGate = null;
        await push;
        Directory(backupsPath()).deleteSync(recursive: true);
        copyTree(frozen.path, backupsPath());
        frozen.deleteSync(recursive: true);
      }

      Future<void> crashDuringUpload() async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(instance.path, 'plugins/Fresh.jar', 'fresh');
        _write(remote.folder.path, 'server.properties', 'old');
        remote.currentState = PterodactylTransferRemoteState.running;
        await freezeDuringUpload(() => pushLocal(transfers));
        _write(remote.folder.path, 'server.properties', 'ne');
        File(p.join(remote.folder.path, 'plugins/Fresh.jar')).deleteSync();
        remote.currentState = PterodactylTransferRemoteState.offline;
        remote.startCount = 0;
      }

      test(
        'Ctrl+C during upload restores the Remote from its backup',
        () async {
          final PterodactylLocalInstance instance = local.seed('local');
          _write(instance.path, 'server.properties', 'new');
          _write(remote.folder.path, 'server.properties', 'old');
          remote.currentState = PterodactylTransferRemoteState.running;
          remote.applyGate = Completer<void>();
          final Future<PterodactylTransferResult> push = pushLocal(transfers);
          await _waitForApply(remote, push);

          interrupts.add(ProcessSignal.sigint);
          await Future<void>.delayed(Duration.zero);
          remote.failApplyAfterMutation = true;
          remote.applyGate!.complete();
          final Object failure = await push.then<Object>(
            (_) => fail('push succeeded'),
            onError: (Object error) => error,
          );

          expect('$failure', contains('interrupted'));
          expect('$failure', contains('restored from backup'));
          expect(remoteText('server.properties'), 'old');
          expect(_latestRecoveryStatus(temporary.path), 'rolled_back');
          expect(remote.startCount, 1);
          expect(remote.currentState, PterodactylTransferRemoteState.running);
        },
      );

      test('Ctrl+C after the upload finished completes the push', () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        remote.applyGate = Completer<void>();
        final Future<PterodactylTransferResult> push = pushLocal(transfers);
        await _waitForApply(remote, push);

        interrupts.add(ProcessSignal.sigint);
        await Future<void>.delayed(Duration.zero);
        remote.applyGate!.complete();
        await push;

        expect(remoteText('server.properties'), 'new');
        expect(remote.restoreCount, 0);
      });

      test('Ctrl+C before upload stops without touching the Remote', () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        remote.currentState = PterodactylTransferRemoteState.running;
        remote.onStop = () => interrupts.add(ProcessSignal.sigint);

        final Object failure = await pushLocal(transfers).then<Object>(
          (_) => fail('push succeeded'),
          onError: (Object error) => error,
        );

        expect('$failure', contains('interrupted'));
        expect(remote.applyCount, 0);
        expect(remote.startCount, 1);
        expect(_backupRoots(temporary.path), isEmpty);
      });

      test('an unfinished upload blocks Push and Pull until handled', () async {
        await crashDuringUpload();

        final PterodactylIncompleteTransfer? unfinished = await transfers
            .findIncompleteTransfer(
              profileId: 'panel',
              serverIdentifier: 'abc123',
            );
        expect(unfinished, isNotNull);
        expect(unfinished!.canResume, isTrue);
        expect(unfinished.localInstanceName, 'local');
        expect(unfinished.remoteWasRunning, isTrue);
        expect(
          unfinished.backupName,
          p.basename(_backupRoots(temporary.path).single.path),
        );
        await expectLater(
          pushLocal(transfers),
          throwsA(isA<PterodactylIncompleteTransferException>()),
        );
        await expectLater(
          transfers.planPull(
            profileId: 'panel',
            serverIdentifier: 'abc123',
            localInstanceName: 'copy',
          ),
          throwsA(isA<PterodactylIncompleteTransferException>()),
        );
      });

      test('an unfinished upload can be restored from its backup', () async {
        await crashDuringUpload();
        final PterodactylIncompleteTransfer unfinished = (await transfers
            .findIncompleteTransfer(
              profileId: 'panel',
              serverIdentifier: 'abc123',
            ))!;
        // An earlier crash between metadata renames must not block recovery.
        File(
          '${unfinished.recoveryManifestPath}.previous',
        ).writeAsStringSync('{}');

        final PterodactylTransferRestoreResult restored = await transfers
            .restoreIncompleteTransfer(unfinished);

        expect(remoteText('server.properties'), 'old');
        expect(restored.remoteRestarted, isTrue);
        expect(remote.currentState, PterodactylTransferRemoteState.running);
        expect(
          await transfers.findIncompleteTransfer(
            profileId: 'panel',
            serverIdentifier: 'abc123',
          ),
          isNull,
        );
      });

      test('an unfinished upload can be resumed', () async {
        await crashDuringUpload();
        final PterodactylIncompleteTransfer unfinished = (await transfers
            .findIncompleteTransfer(
              profileId: 'panel',
              serverIdentifier: 'abc123',
            ))!;

        final PterodactylTransferResult result = await transfers
            .resumeIncompleteTransfer(unfinished);

        expect(remoteText('server.properties'), 'new');
        expect(remoteText('plugins/Fresh.jar'), 'fresh');
        expect(result.remoteRestarted, isTrue);
        expect(
          await transfers.findIncompleteTransfer(
            profileId: 'panel',
            serverIdentifier: 'abc123',
          ),
          isNull,
        );
      });

      test('resume refuses Local files changed since the upload', () async {
        await crashDuringUpload();
        final PterodactylIncompleteTransfer unfinished = (await transfers
            .findIncompleteTransfer(
              profileId: 'panel',
              serverIdentifier: 'abc123',
            ))!;
        _write(
          local.instances['plugin:local']!.path,
          'server.properties',
          'edited later',
        );

        await expectLater(
          transfers.resumeIncompleteTransfer(unfinished),
          throwsStateError,
        );
        expect(remoteText('server.properties'), 'ne');
      });

      test('a backup whose upload never started is removed quietly', () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        final Directory frozen = Directory(p.join(temporary.path, 'frozen'));
        remote.onSnapshot = (int count) async {
          if (count == 4) copyTree(backupsPath(), frozen.path);
        };
        await pushLocal(transfers);
        remote.onSnapshot = null;
        copyTree(frozen.path, backupsPath());
        expect(_backupRoots(temporary.path), hasLength(1));

        expect(
          await transfers.findIncompleteTransfer(
            profileId: 'panel',
            serverIdentifier: 'abc123',
          ),
          isNull,
        );
        expect(_backupRoots(temporary.path), isEmpty);
      });

      // Strips the Local context, like records written before resume.
      void downgradeToLegacy(File manifest, {String? status}) {
        const Set<String> localContext = <String>{
          'local_instance_name',
          'local_consumer',
          'local_instance_path',
          'mode',
          'source_fingerprint',
          'remote_was_running',
          'planned_changes',
          'relink',
          'start_if_stopped',
        };
        final Map<String, Object?> legacy = _json(manifest.path)
          ..removeWhere((String key, Object? _) => localContext.contains(key))
          ..['schema_version'] = 1;
        if (status != null) legacy['status'] = status;
        manifest.writeAsStringSync(jsonEncode(legacy));
      }

      Future<PterodactylIncompleteTransfer> unfinishedPush() async =>
          (await transfers.findIncompleteTransfer(
            profileId: 'panel',
            serverIdentifier: 'abc123',
          ))!;

      test(
        'resume skips a replaced jar the crashed push already deleted',
        () async {
          final PterodactylLocalInstance instance = local.seed('local');
          _write(instance.path, 'plugins/Foo-1.1.jar', 'new jar');
          _write(remote.folder.path, 'plugins/Foo-1.0.jar', 'old jar');
          // The process died after the old jar was deleted but before the
          // record said so.
          await freezeDuringUpload(() => pushLocal(transfers));

          await transfers.resumeIncompleteTransfer(await unfinishedPush());

          expect(remoteText('plugins/Foo-1.1.jar'), 'new jar');
          expect(
            File(
              p.join(remote.folder.path, 'plugins/Foo-1.0.jar'),
            ).existsSync(),
            isFalse,
          );
          expect(
            await transfers.findIncompleteTransfer(
              profileId: 'panel',
              serverIdentifier: 'abc123',
            ),
            isNull,
          );
        },
      );

      test('a stale restore never repeats one already handled', () async {
        StorageSettings(
          p.join(temporary.path, '.multiplexor'),
        ).saveKeepDownloads(true);
        await crashDuringUpload();
        final PterodactylIncompleteTransfer unfinished = await unfinishedPush();
        await transfers.restoreIncompleteTransfer(unfinished);
        final int restores = remote.restoreCount;
        _write(remote.folder.path, 'server.properties', 'edited since');

        await expectLater(
          transfers.restoreIncompleteTransfer(unfinished),
          throwsA(
            isA<StateError>().having(
              (StateError error) => error.message,
              'message',
              contains('already handled'),
            ),
          ),
        );
        expect(remote.restoreCount, restores);
        expect(remoteText('server.properties'), 'edited since');
      });

      test('a stale resume never repeats one already finished', () async {
        StorageSettings(
          p.join(temporary.path, '.multiplexor'),
        ).saveKeepDownloads(true);
        await crashDuringUpload();
        final PterodactylIncompleteTransfer unfinished = await unfinishedPush();
        await transfers.resumeIncompleteTransfer(unfinished);
        final int applies = remote.applyCount;

        await expectLater(
          transfers.resumeIncompleteTransfer(unfinished),
          throwsA(
            isA<StateError>().having(
              (StateError error) => error.message,
              'message',
              contains('already handled'),
            ),
          ),
        );
        expect(remote.applyCount, applies);
      });

      test('resume keeps the relink and start choices of the push', () async {
        final PterodactylLocalInstance instance = local.seed('local');
        _write(instance.path, 'server.properties', 'new');
        _write(remote.folder.path, 'server.properties', 'old');
        await freezeDuringUpload(() async {
          final PterodactylTransferPlan plan = await transfers.planPush(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
          );
          return transfers.push(
            localInstanceName: 'local',
            profileId: 'panel',
            serverIdentifier: 'abc123',
            expectedPlanToken: plan.confirmationToken,
            relink: true,
            startIfStopped: true,
          );
        });
        // Back to the state at the crash: unlinked and stopped.
        File(
          p.join(instance.path, PterodactylTransferLinkStore.fileName),
        ).deleteSync();
        remote.currentState = PterodactylTransferRemoteState.offline;
        remote.startCount = 0;

        final PterodactylTransferResult result = await transfers
            .resumeIncompleteTransfer(await unfinishedPush());

        expect(result.linkPersisted, isTrue);
        expect(result.remoteRestarted, isTrue);
        expect(remote.startCount, 1);
      });

      group('discarding a record', () {
        test('keeps Remote files and unblocks Push', () async {
          await crashDuringUpload();
          final PterodactylIncompleteTransfer unfinished =
              await unfinishedPush();

          await transfers.discardIncompleteTransfer(unfinished);

          expect(remoteText('server.properties'), 'ne');
          expect(remote.restoreCount, 0);
          expect(_backupRoots(temporary.path), isEmpty);
          expect(
            await transfers.findIncompleteTransfer(
              profileId: 'panel',
              serverIdentifier: 'abc123',
            ),
            isNull,
          );
          await pushLocal(transfers);
          expect(remoteText('server.properties'), 'new');
        });

        test('marks a kept backup discarded', () async {
          StorageSettings(
            p.join(temporary.path, '.multiplexor'),
          ).saveKeepDownloads(true);
          await crashDuringUpload();

          await transfers.discardIncompleteTransfer(await unfinishedPush());

          expect(_latestRecoveryStatus(temporary.path), 'discarded');
          expect(
            await transfers.findIncompleteTransfer(
              profileId: 'panel',
              serverIdentifier: 'abc123',
            ),
            isNull,
          );
        });

        test('retires a legacy record without rewriting it', () async {
          StorageSettings(
            p.join(temporary.path, '.multiplexor'),
          ).saveKeepDownloads(true);
          await crashDuringUpload();
          final File manifest = File(
            (await unfinishedPush()).recoveryManifestPath,
          );
          downgradeToLegacy(manifest, status: 'rollback_failed');
          final PterodactylIncompleteTransfer unfinished =
              await unfinishedPush();
          expect(unfinished.canResume, isFalse);

          await transfers.discardIncompleteTransfer(unfinished);

          expect(manifest.existsSync(), isFalse);
          expect(
            Directory(unfinished.backupPath).existsSync(),
            isTrue,
            reason: 'kept downloads keep the backup files',
          );
          expect(
            await transfers.findIncompleteTransfer(
              profileId: 'panel',
              serverIdentifier: 'abc123',
            ),
            isNull,
          );
        });

        test('refuses a record another process already handled', () async {
          StorageSettings(
            p.join(temporary.path, '.multiplexor'),
          ).saveKeepDownloads(true);
          await crashDuringUpload();
          final PterodactylIncompleteTransfer unfinished =
              await unfinishedPush();
          await transfers.restoreIncompleteTransfer(unfinished);

          await expectLater(
            transfers.discardIncompleteTransfer(unfinished),
            throwsA(
              isA<StateError>().having(
                (StateError error) => error.message,
                'message',
                contains('already handled'),
              ),
            ),
          );
          expect(_latestRecoveryStatus(temporary.path), 'restored');
        });
      });

      test('a restored legacy record is retired, not rewritten', () async {
        StorageSettings(
          p.join(temporary.path, '.multiplexor'),
        ).saveKeepDownloads(true);
        await crashDuringUpload();
        final File manifest = File(
          (await unfinishedPush()).recoveryManifestPath,
        );
        downgradeToLegacy(manifest);

        await transfers.restoreIncompleteTransfer(await unfinishedPush());

        expect(remoteText('server.properties'), 'old');
        expect(manifest.existsSync(), isFalse);
      });
    });

    test('temp folders of a process that exited are removed', () async {
      final String tmp = p.join(
        temporary.path,
        '.multiplexor',
        'pterodactyl-transfers',
        'tmp',
      );
      final Directory stale = Directory(p.join(tmp, 'session-1-dead'))
        ..createSync(recursive: true);
      _write(stale.path, 'snapshot-x/world/level.dat', 'leftover');
      File(p.join(tmp, 'session-1-dead.lock')).writeAsStringSync('');
      final Directory live = Directory(p.join(tmp, 'session-2-live'))
        ..createSync(recursive: true);
      final File liveLock = File(p.join(tmp, 'session-2-live.lock'))
        ..writeAsStringSync('');
      final Uri? packageConfig = await Isolate.packageConfig;
      final File holder = File(p.join(temporary.path, 'hold.dart'))
        ..writeAsStringSync('''
import 'dart:io';

Future<void> main(List<String> arguments) async {
  final RandomAccessFile handle = File(arguments.single).openSync(
    mode: FileMode.append,
  );
  handle.lockSync(FileLock.exclusive);
  print('locked');
  await stdin.first;
}
''');
      final Process owner =
          await Process.start(Platform.resolvedExecutable, <String>[
            '--packages=${File.fromUri(packageConfig!).path}',
            holder.path,
            liveLock.path,
          ]);
      addTearDown(owner.kill);
      await owner.stdout
          .transform(utf8.decoder)
          .firstWhere((String line) => line.contains('locked'));
      final PterodactylLocalInstance instance = local.seed('local');
      _write(instance.path, 'server.properties', 'new');

      await service.planPush(
        localInstanceName: 'local',
        profileId: 'panel',
        serverIdentifier: 'abc123',
      );

      expect(stale.existsSync(), isFalse);
      expect(File(p.join(tmp, 'session-1-dead.lock')).existsSync(), isFalse);
      expect(live.existsSync(), isTrue);
      owner.stdin.writeln('done');
      await owner.exitCode;
    }, skip: Platform.isWindows);
  });
}

void _write(String root, String relative, String contents) {
  final File file = File(p.joinAll(<String>[root, ...p.posix.split(relative)]));
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(contents);
}

Map<String, Object?> _json(String path) {
  final Object? decoded = jsonDecode(File(path).readAsStringSync());
  return decoded! as Map<String, Object?>;
}

String _latestRecoveryStatus(String temporaryPath) {
  final List<File> manifests =
      Directory(
            p.join(
              temporaryPath,
              '.multiplexor',
              'pterodactyl-transfers',
              'backups',
            ),
          )
          .listSync(recursive: true)
          .whereType<File>()
          .where((File file) {
            return p.basename(file.path) == 'recovery.json';
          })
          .toList(growable: false);
  expect(manifests, hasLength(1));
  return _json(manifests.single.path)['status']! as String;
}

List<Directory> _backupRoots(String temporaryPath) {
  final Directory backups = Directory(
    p.join(temporaryPath, '.multiplexor', 'pterodactyl-transfers', 'backups'),
  );
  return backups.existsSync()
      ? backups.listSync().whereType<Directory>().toList(growable: false)
      : <Directory>[];
}

Future<void> _waitForApply(
  _FakeRemoteGateway remote,
  Future<PterodactylTransferResult> transfer,
) => Future.any<void>(<Future<void>>[
  remote.applyStarted.future,
  transfer.then<void>((_) => fail('Transfer completed before apply started.')),
]).timeout(const Duration(seconds: 10));

PterodactylTransferRemoteTarget _target({
  String uuid = 'uuid-abc123',
  String? launchJar,
  String? launchArgsFile,
  String? installStatus,
  bool nodeUnderMaintenance = false,
}) => PterodactylTransferRemoteTarget(
  profileId: 'panel',
  identifier: 'abc123',
  uuid: uuid,
  name: 'Survival',
  launchJar: launchJar,
  launchArgsFile: launchArgsFile,
  installStatus: installStatus,
  nodeUnderMaintenance: nodeUnderMaintenance,
);

final class _FakeLocalGateway implements PterodactylLocalInstanceGateway {
  _FakeLocalGateway(this.rootPath) {
    Directory(rootPath).createSync(recursive: true);
  }

  final String rootPath;
  final Map<String, PterodactylLocalInstance> instances =
      <String, PterodactylLocalInstance>{};
  final Set<String> running = <String>{};
  String activeConsumer = 'plugin';

  PterodactylLocalInstance seed(String name, {String consumer = 'plugin'}) {
    final Directory directory = Directory(p.join(rootPath, consumer, name))
      ..createSync(recursive: true);
    final PterodactylLocalInstance instance = PterodactylLocalInstance(
      name: name,
      consumer: consumer,
      path: directory.path,
    );
    instances['$consumer:$name'] = instance;
    return instance;
  }

  @override
  Future<String> currentConsumer() async => activeConsumer;

  @override
  Future<PterodactylLocalInstance> createStopped(
    String name, {
    String? consumer,
  }) async {
    final String selectedConsumer = consumer ?? activeConsumer;
    if (instances.containsKey('$selectedConsumer:$name')) {
      throw StateError('Local instance already exists: $name');
    }
    final PterodactylLocalInstance instance = seed(
      name,
      consumer: selectedConsumer,
    );
    Directory(p.join(instance.path, 'plugins')).createSync();
    Directory(p.join(instance.path, 'logs')).createSync();
    _write(instance.path, 'eula.txt', 'eula=true');
    _write(instance.path, '.server-source', 'isolated=true\n');
    return instance;
  }

  @override
  Future<void> delete(PterodactylLocalInstance instance) async {
    Directory(instance.path).deleteSync(recursive: true);
    instances.remove('${instance.consumer}:${instance.name}');
    running.remove(instance.name);
  }

  @override
  Future<bool> isRunning(PterodactylLocalInstance instance) async =>
      running.contains(instance.name);

  @override
  Future<PterodactylLocalInstance> resolve(
    String name, {
    String? consumer,
  }) async {
    final String selectedConsumer = consumer ?? activeConsumer;
    final PterodactylLocalInstance? instance =
        instances['$selectedConsumer:$name'];
    if (instance == null) throw StateError('Local instance not found: $name');
    return instance;
  }

  @override
  Future<void> start(PterodactylLocalInstance instance) async {
    running.add(instance.name);
  }

  @override
  Future<void> stop(PterodactylLocalInstance instance) async {
    running.remove(instance.name);
  }
}

final class _FakeRemoteGateway implements PterodactylTransferRemoteGateway {
  _FakeRemoteGateway(String path) : folder = Directory(path)..createSync();

  final Directory folder;
  PterodactylTransferRemoteTarget target = _target();
  PterodactylTransferRemoteState currentState =
      PterodactylTransferRemoteState.offline;
  final List<String?> installStatuses = <String?>[];
  int resolveTargetCount = 0;
  int stopCount = 0;
  int startCount = 0;
  int snapshotCount = 0;
  int applyCount = 0;
  int restoreCount = 0;
  int stateCountAfterStart = 0;
  final List<PterodactylTransferRemoteState> statesAfterStart =
      <PterodactylTransferRemoteState>[];
  void Function()? onStop;
  void Function(int count)? onResolveTarget;
  Future<void> Function(int count)? onSnapshot;
  Completer<void>? applyGate;
  final Completer<void> applyStarted = Completer<void>();
  bool failApplyAfterMutation = false;
  final List<String> appliedDeletes = <String>[];
  bool corruptAfterApply = false;
  bool failRollbackVerification = false;

  @override
  Future<PterodactylTransferBackendSession> openBackend(
    PterodactylTransferRemoteTarget target,
  ) async => _FakeBackendSession(this);

  @override
  Future<PterodactylTransferRemoteTarget> resolveTarget({
    required String profileId,
    required String serverIdentifier,
  }) async {
    resolveTargetCount++;
    onResolveTarget?.call(resolveTargetCount);
    final String? installStatus = installStatuses.isEmpty
        ? target.installStatus
        : installStatuses.removeAt(0);
    return PterodactylTransferRemoteTarget(
      profileId: target.profileId,
      identifier: target.identifier,
      uuid: target.uuid,
      name: target.name,
      installStatus: installStatus,
      launchJar: target.launchJar,
      launchArgsFile: target.launchArgsFile,
      nodeUnderMaintenance: target.nodeUnderMaintenance,
    );
  }

  @override
  Future<void> start(PterodactylTransferRemoteTarget target) async {
    startCount++;
    if (statesAfterStart.isEmpty) {
      currentState = PterodactylTransferRemoteState.running;
    }
  }

  @override
  Future<PterodactylTransferRemoteState> state(
    PterodactylTransferRemoteTarget target,
  ) async {
    if (startCount > 0) {
      stateCountAfterStart++;
      if (statesAfterStart.isNotEmpty) {
        currentState = statesAfterStart.removeAt(0);
      }
    }
    return currentState;
  }

  @override
  Future<void> stop(PterodactylTransferRemoteTarget target) async {
    stopCount++;
    onStop?.call();
    currentState = PterodactylTransferRemoteState.offline;
  }
}

final class _FakeBackendSession implements PterodactylTransferBackendSession {
  _FakeBackendSession(this.remote);

  final _FakeRemoteGateway remote;
  bool closed = false;

  @override
  Future<void> snapshotTo(String destinationPath) async {
    _requireOpen();
    remote.snapshotCount++;
    await remote.onSnapshot?.call(remote.snapshotCount);
    await _copyManifest(
      sourcePath: remote.folder.path,
      targetPath: destinationPath,
      mode: PterodactylTransferMode.mirror,
    );
  }

  @override
  Future<void> applyFrom({
    required String sourcePath,
    required PterodactylTransferMode mode,
    List<String> deletePaths = const <String>[],
  }) async {
    _requireOpen();
    remote.applyCount++;
    remote.appliedDeletes.addAll(deletePaths);
    if (!remote.applyStarted.isCompleted) remote.applyStarted.complete();
    final Completer<void>? gate = remote.applyGate;
    if (gate != null) await gate.future;
    await _copyManifest(
      sourcePath: sourcePath,
      targetPath: remote.folder.path,
      mode: mode,
      excludeTarget: _fakeTransferExcluded,
    );
    for (final String deleted in deletePaths) {
      File(
        p.joinAll(<String>[remote.folder.path, ...p.posix.split(deleted)]),
      ).deleteSync();
    }
    if (remote.corruptAfterApply) {
      _write(remote.folder.path, 'server.properties', 'corrupt');
    }
    if (remote.failApplyAfterMutation) {
      throw StateError('simulated synchronous upload failure');
    }
  }

  @override
  Future<void> restoreFrom(String backupPath) async {
    _requireOpen();
    remote.restoreCount++;
    await _copyManifest(
      sourcePath: backupPath,
      targetPath: remote.folder.path,
      mode: PterodactylTransferMode.mirror,
    );
    if (remote.failRollbackVerification) {
      _write(remote.folder.path, 'rollback-corruption.txt', 'corrupt');
    }
  }

  @override
  Future<void> close() async {
    closed = true;
  }

  void _requireOpen() {
    if (closed) throw StateError('fake backend is closed');
  }
}

Future<void> _copyManifest({
  required String sourcePath,
  required String targetPath,
  required PterodactylTransferMode mode,
  bool Function(String path)? excludeTarget,
}) async {
  const PterodactylTransferFileEngine engine = PterodactylTransferFileEngine();
  final PterodactylTransferFileManifest source = await engine.scan(
    sourcePath,
    allowSymlinks: false,
  );
  final PterodactylTransferFileManifest target = await engine.scan(
    targetPath,
    exclude: excludeTarget,
    allowSymlinks: false,
  );
  // Like rclone copy, an update never deletes; deletePaths do that.
  await engine.apply(
    source: source,
    targetRootPath: targetPath,
    changes: engine
        .diff(source: source, target: target, mode: mode)
        .where(
          (PterodactylTransferChange change) =>
              mode == PterodactylTransferMode.mirror ||
              change.kind != PterodactylTransferChangeKind.delete,
        )
        .toList(growable: false),
    operationId: 'fake-${DateTime.now().microsecondsSinceEpoch}',
  );
}

bool _fakeTransferExcluded(String relativePath) {
  return PterodactylTransferPathPolicy.excludes(relativePath);
}

final class _ControlledFileHasher {
  _ControlledFileHasher({this.failedIndex});

  final int? failedIndex;
  final List<Completer<void>> started = List<Completer<void>>.generate(
    6,
    (_) => Completer<void>(),
  );
  final List<Completer<void>> release = List<Completer<void>>.generate(
    6,
    (_) => Completer<void>(),
  );
  int active = 0;
  int maximumActive = 0;

  Future<String> hash(File file) async {
    final int index = int.parse(p.basenameWithoutExtension(file.path));
    active++;
    if (active > maximumActive) maximumActive = active;
    started[index].complete();
    try {
      await release[index].future;
      if (index == failedIndex) throw StateError('simulated hash failure');
      return sha256.convert(await file.readAsBytes()).toString();
    } finally {
      active--;
    }
  }

  void releaseAll() {
    for (final Completer<void> item in release) {
      if (!item.isCompleted) item.complete();
    }
  }
}
