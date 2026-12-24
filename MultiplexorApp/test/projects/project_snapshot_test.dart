import 'dart:async';
import 'dart:io';

import 'package:multiplexor/services/projects/project_files.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory fixture;
  setUp(() {
    fixture = Directory(
      Directory.systemTemp
          .createTempSync('project-snapshot-')
          .resolveSymbolicLinksSync(),
    );
  });
  tearDown(() => fixture.deleteSync(recursive: true));

  test('large trees leave the worker event loop responsive', () async {
    Directory source = Directory(p.join(fixture.path, 'source'))..createSync();
    for (int index = 0; index < 256; index++) {
      File(p.join(source.path, '$index')).writeAsStringSync('$index');
    }
    int heartbeats = 0;
    Timer timer = Timer.periodic(Duration.zero, (_) => heartbeats++);
    try {
      ProjectSourceTree tree = await indexProjectSources(
        source.path,
        filterSources: false,
      );
      await syncProjectTree(tree, p.join(fixture.path, 'sandbox'));
      expect(heartbeats, greaterThan(0));
    } finally {
      timer.cancel();
    }
  });

  test(
    'synced inputs preserve bytes, empty directories and isolation',
    () async {
      Directory source = Directory(p.join(fixture.path, 'source'));
      File input = File(p.join(source.path, 'nested', 'payload.bin'));
      input.parent.createSync(recursive: true);
      input.writeAsBytesSync(
        List<int>.generate(131073, (int index) => index % 256),
      );
      Directory(p.join(source.path, 'empty')).createSync();
      File(
        p.join(source.path, '.env.example'),
      ).writeAsStringSync('captured input');
      ProjectSourceTree tree = await indexProjectSources(
        source.path,
        filterSources: false,
      );
      Directory first = Directory(p.join(fixture.path, 'first'));
      Directory second = Directory(p.join(fixture.path, 'second'));
      for (Directory destination in <Directory>[first, second]) {
        await syncProjectTree(tree, destination.path);
        expect(
          File(
            p.join(destination.path, 'nested', 'payload.bin'),
          ).readAsBytesSync(),
          input.readAsBytesSync(),
        );
        expect(
          Directory(p.join(destination.path, 'empty')).existsSync(),
          isTrue,
        );
        expect(
          File(p.join(destination.path, '.env.example')).readAsStringSync(),
          'captured input',
        );
      }
      File(
        p.join(first.path, 'nested', 'payload.bin'),
      ).writeAsStringSync('changed');
      expect(
        File(p.join(second.path, 'nested', 'payload.bin')).readAsBytesSync(),
        input.readAsBytesSync(),
      );
      expect(input.lengthSync(), 131073);
    },
  );

  test('single-file inputs preserve executable bits', () async {
    File input = File(p.join(fixture.path, 'wrapper'))
      ..writeAsStringSync('#!/bin/sh\nexit 0\n');
    expect(Process.runSync('chmod', <String>['755', input.path]).exitCode, 0);
    File output = File(p.join(fixture.path, 'sandbox', 'gradlew'));
    ProjectSourceTree tree = await indexProjectSources(
      input.path,
      boundary: fixture.path,
      filterSources: false,
    );
    await syncProjectTree(tree, output.path);
    expect(output.readAsStringSync(), input.readAsStringSync());
    expect(output.statSync().mode & 0x49, 0x49);
    expect((await Process.run(output.path, <String>[])).exitCode, 0);
  }, skip: Platform.isWindows);

  test('links cannot leave their source boundary', () async {
    Directory source = Directory(p.join(fixture.path, 'source'))..createSync();
    File outside = File(p.join(fixture.path, 'outside'))
      ..writeAsStringSync('outside');
    Link(p.join(source.path, 'link')).createSync(outside.path);
    await expectLater(
      indexProjectSources(source.path),
      throwsA(isA<FileSystemException>()),
    );
    expect(outside.readAsStringSync(), 'outside');
  }, skip: Platform.isWindows);

  test(
    'resync copies changed files, removes deleted ones and keeps build output',
    () async {
      Directory source = Directory(p.join(fixture.path, 'source'));
      File kept = File(p.join(source.path, 'src', 'Kept.java'))
        ..createSync(recursive: true)
        ..writeAsStringSync('kept');
      File edited = File(p.join(source.path, 'src', 'Edited.java'))
        ..writeAsStringSync('first');
      File removed = File(p.join(source.path, 'src', 'old', 'Removed.java'))
        ..createSync(recursive: true)
        ..writeAsStringSync('removed');
      String destination = p.join(fixture.path, 'workspace');
      Map<String, String> installed = <String, String>{};
      await syncProjectTree(
        await indexProjectSources(source.path),
        destination,
        installed: installed,
      );
      File keptCopy = File(p.join(destination, 'src', 'Kept.java'));
      DateTime stamp = keptCopy.lastModifiedSync();
      List<String> outputs = <String>[
        'build/classes/Kept.class',
        'out/production/Kept.class',
        '.gradle/8.14/fileHashes.bin',
        'src/generated/Generated.java',
      ];
      for (String output in outputs) {
        File(p.join(destination, output))
          ..createSync(recursive: true)
          ..writeAsStringSync('output');
      }
      edited.writeAsStringSync('second edit');
      removed.parent.deleteSync(recursive: true);
      File(p.join(source.path, 'src', 'Added.java')).writeAsStringSync('added');
      await syncProjectTree(
        await indexProjectSources(source.path),
        destination,
        installed: installed,
      );
      expect(keptCopy.readAsStringSync(), 'kept');
      expect(keptCopy.lastModifiedSync(), stamp);
      expect(
        File(p.join(destination, 'src', 'Edited.java')).readAsStringSync(),
        'second edit',
      );
      expect(
        File(p.join(destination, 'src', 'Added.java')).readAsStringSync(),
        'added',
      );
      expect(
        FileSystemEntity.typeSync(p.join(destination, 'src', 'old')),
        FileSystemEntityType.notFound,
      );
      for (String output in outputs) {
        expect(File(p.join(destination, output)).existsSync(), isTrue);
      }
      expect(installed.keys.toSet(), <String>{
        p.join('src', 'Kept.java'),
        p.join('src', 'Edited.java'),
        p.join('src', 'Added.java'),
      });
      expect(kept.readAsStringSync(), 'kept');
    },
  );

  test('case-only renames leave the renamed files in place', () async {
    File probe = File(p.join(fixture.path, 'case-probe'))..createSync();
    bool folds = File(p.join(fixture.path, 'CASE-PROBE')).existsSync();
    probe.deleteSync();
    if (!folds) {
      markTestSkipped('The temp volume is case-sensitive');
      return;
    }
    Directory source = Directory(p.join(fixture.path, 'source'));
    File(p.join(source.path, 'pkg', 'Foo', 'A.java'))
      ..createSync(recursive: true)
      ..writeAsStringSync('class A {}');
    File(p.join(source.path, 'Plugin.yml')).writeAsStringSync('name: x');
    String destination = p.join(fixture.path, 'workspace');
    Map<String, String> installed = <String, String>{};
    await syncProjectTree(
      await indexProjectSources(source.path, filterSources: false),
      destination,
      installed: installed,
    );
    Directory(
      p.join(source.path, 'pkg', 'Foo'),
    ).renameSync(p.join(source.path, 'pkg', 'foo'));
    File(
      p.join(source.path, 'Plugin.yml'),
    ).renameSync(p.join(source.path, 'plugin.yml'));
    await syncProjectTree(
      await indexProjectSources(source.path, filterSources: false),
      destination,
      installed: installed,
    );
    expect(installed.keys.toSet(), <String>{
      p.join('pkg', 'foo', 'A.java'),
      'plugin.yml',
    });
    expect(
      File(p.join(destination, 'pkg', 'foo', 'A.java')).readAsStringSync(),
      'class A {}',
    );
    expect(
      Directory(
        p.join(destination, 'pkg'),
      ).listSync().map((FileSystemEntity entry) => p.basename(entry.path)),
      <String>['foo'],
    );
    expect(
      Directory(
        destination,
      ).listSync().whereType<File>().map((File file) => p.basename(file.path)),
      <String>['plugin.yml'],
    );
  });

  test('a workspace copy rewritten at the same length is replaced', () async {
    Directory source = Directory(p.join(fixture.path, 'source'))..createSync();
    File(p.join(source.path, 'Main.java')).writeAsStringSync('original');
    String destination = p.join(fixture.path, 'workspace');
    Map<String, String> installed = <String, String>{};
    ProjectSourceTree tree = await indexProjectSources(source.path);
    await syncProjectTree(tree, destination, installed: installed);
    File copy = File(p.join(destination, 'Main.java'));
    DateTime stamp = copy.lastModifiedSync();
    copy.writeAsStringSync('rewrite!');
    copy.setLastModifiedSync(stamp.add(const Duration(seconds: 3)));
    await syncProjectTree(tree, destination, installed: installed);
    expect(copy.readAsStringSync(), 'original');
  });

  test('snapshots keep captured content after the source changes', () async {
    Directory source = Directory(p.join(fixture.path, 'source'))..createSync();
    File main = File(p.join(source.path, 'Main.java'))
      ..writeAsStringSync('captured');
    File(p.join(source.path, 'Copy.java')).writeAsStringSync('captured');
    File other = File(p.join(source.path, 'Other.java'))
      ..writeAsStringSync('other');
    Directory snapshots = Directory(p.join(fixture.path, 'snapshots'));
    ProjectSourceTree indexed = await indexProjectSources(source.path);
    ProjectSourceTree tree = await snapshotProjectSources(
      indexed,
      snapshots,
      <String>['Main.java', 'Copy.java'],
    );
    expect(snapshots.listSync(), hasLength(1));
    main.writeAsStringSync('edited after capture');
    String destination = p.join(fixture.path, 'workspace');
    await syncProjectTree(tree, destination);
    expect(
      File(p.join(destination, 'Main.java')).readAsStringSync(),
      'captured',
    );
    expect(
      File(p.join(destination, 'Copy.java')).readAsStringSync(),
      'captured',
    );
    expect(File(p.join(destination, 'Other.java')).readAsStringSync(), 'other');
    expect(tree.hash, indexed.hash);
    other.writeAsStringSync('unlisted files still read the source');
    await expectLater(
      syncProjectTree(tree, p.join(fixture.path, 'second')),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('a file edited before its snapshot is reported', () async {
    final Directory source = Directory(p.join(fixture.path, 'source'))
      ..createSync();
    final File main = File(p.join(source.path, 'Main.java'))
      ..writeAsStringSync('captured');
    final ProjectSourceTree tree = await indexProjectSources(source.path);
    expect(projectSourcesChanged(tree), isFalse);
    main.writeAsStringSync('edited after capture');
    expect(projectSourcesChanged(tree), isTrue);
    await expectLater(
      snapshotProjectSources(
        tree,
        Directory(p.join(fixture.path, 'snapshots')),
        <String>['Main.java'],
      ),
      throwsA(isA<ProjectSourceChangedException>()),
    );
  });

  test('cached hashes are reused while size and timestamp match', () async {
    Directory source = Directory(p.join(fixture.path, 'source'))..createSync();
    File file = File(p.join(source.path, 'Main.java'))
      ..writeAsStringSync('aaaa');
    final stamp = DateTime.utc(2026, 1, 1);
    file.setLastModifiedSync(stamp);
    File cache = File(p.join(fixture.path, 'index.json'));
    ProjectSourceTree first = await indexProjectSources(
      source.path,
      cache: cache,
    );
    expect(cache.existsSync(), isTrue);
    file.writeAsStringSync('bbbb');
    file.setLastModifiedSync(stamp);
    ProjectSourceTree cached = await indexProjectSources(
      source.path,
      cache: cache,
    );
    expect(cached.hash, first.hash);
    file.writeAsStringSync('ccccc');
    ProjectSourceTree changed = await indexProjectSources(
      source.path,
      cache: cache,
    );
    expect(changed.hash, isNot(first.hash));
  });

  test('a source edited between capture and sync fails the sync', () async {
    Directory source = Directory(p.join(fixture.path, 'source'))..createSync();
    File file = File(p.join(source.path, 'Main.java'))
      ..writeAsStringSync('first');
    ProjectSourceTree tree = await indexProjectSources(source.path);
    file.writeAsStringSync('edited after capture');
    await expectLater(
      syncProjectTree(tree, p.join(fixture.path, 'workspace')),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('only build files count as definitions', () {
    for (String path in <String>[
      'build.gradle',
      'settings.gradle.kts',
      'gradle.properties',
      'adapters/fabric/gradle.properties',
      'gradle/libs.versions.toml',
      'catalogs/tools.versions.toml',
      'gradle/targets.json',
      'gradle/minecraft-versions/26.3.json',
      'gradle/gradle-daemon-jvm.properties',
      'gradle/wrapper/gradle-wrapper.properties',
      'adapters/fabric/gradle/wrapper/gradle-wrapper.properties',
      'buildSrc/src/main/groovy/Plugin.groovy',
      'buildSrc/src/main/resources/names.json',
      'build-logic/settings.gradle',
      'build-logic/gradle/libs.versions.toml',
      'build-logic/src/main/kotlin/java-rules.gradle.kts',
    ]) {
      expect(projectDefinitionFile(path), isTrue, reason: path);
    }
    for (String path in <String>[
      'src/main/resources/lang/en_US.toml',
      'src/main/resources/pack/biomes/frogs.json',
      'src/main/resources/log4j2.properties',
      'src/main/resources/gradle/help.json',
      'core/schema/gloss.schema.json',
      'package.json',
      'src/main/java/Main.java',
    ]) {
      expect(projectDefinitionFile(path), isFalse, reason: path);
    }
  });

  test('data files the declaration names count as definitions', () async {
    Directory source = Directory(p.join(fixture.path, 'source'));
    void write(String path, String content) => File(p.join(source.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(content);
    write(
      'gradle/multiplexor.gradle',
      "file('src/main/resources/native-targets.properties')",
    );
    write('src/main/resources/native-targets.properties', 'versions=26.3');
    write('src/main/resources/other.properties', 'name=first');
    Future<String> hash() async {
      ProjectSourceTree tree = await indexProjectSources(source.path);
      expect(tree.definitionHash, await projectDefinitionHash(source));
      return tree.definitionHash;
    }

    String before = await hash();
    write('src/main/resources/other.properties', 'name=second');
    expect(await hash(), before);
    write('src/main/resources/native-targets.properties', 'versions=26.4');
    expect(await hash(), isNot(before));
  });

  test('definition hashes match the build files of a copied tree', () async {
    Directory source = Directory(p.join(fixture.path, 'source'));
    for (String path in <String>[
      'build.gradle',
      'settings.gradle.kts',
      'gradle.properties',
      'gradle/libs.versions.toml',
      'buildSrc/src/main/groovy/Plugin.groovy',
      'src/main/java/Main.java',
    ]) {
      File(p.join(source.path, path))
        ..createSync(recursive: true)
        ..writeAsStringSync(path);
    }
    ProjectSourceTree tree = await indexProjectSources(source.path);
    String copy = p.join(fixture.path, 'copy');
    await syncProjectTree(tree, copy);
    expect(tree.definitionHash, await projectDefinitionHash(Directory(copy)));
    File(p.join(source.path, 'src/main/java/Main.java')).writeAsStringSync('x');
    expect(
      (await indexProjectSources(source.path)).definitionHash,
      tree.definitionHash,
    );
    File(p.join(source.path, 'build.gradle')).writeAsStringSync('changed');
    expect(
      (await indexProjectSources(source.path)).definitionHash,
      isNot(tree.definitionHash),
    );
  });
}
