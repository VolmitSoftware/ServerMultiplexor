import 'dart:io';

import 'package:multiplexor/services/projects/project_deployment.dart';
import 'package:multiplexor/services/projects/project_remote.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_errors.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_model.dart';
import 'package:multiplexor/services/projects/project_source.dart';
import 'package:multiplexor/services/projects/project_store.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/fake_project_remote.dart';

void main() {
  late Directory root;
  late ProjectStore store;
  late ProjectDeployment deployment;
  late Directory destination;

  setUp(() {
    Directory temporary = Directory.systemTemp.createTempSync(
      'project-deployment-',
    );
    root = Directory(temporary.resolveSymbolicLinksSync());
    store = _TestStore(root.path);
    deployment = ProjectDeployment(store);
    destination = Directory(p.join(root.path, 'output'));
  });

  tearDown(() {
    root.deleteSync(recursive: true);
  });

  Future<Map<String, Object?>> artifact(
    String run,
    String project,
    String target, {
    String? filename,
    String contents = 'jar',
    String platform = 'plugin',
    List<String> versions = const <String>['26.1.2-26.3'],
    String role = 'runtime',
  }) async {
    File file = File(
      p.join(
        store.artifactDirectory(project, target).path,
        filename ?? '$project-$target.jar',
      ),
    );
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(contents);
    return <String, Object?>{
      'file': file.path,
      'sha256': await projectFileHash(file),
      'size': file.lengthSync(),
      'role': role,
      'project': project,
      'target': target,
      'platforms': <String>[platform],
      'minecraftVersions': versions,
    };
  }

  void saveRun(
    String id,
    List<Map<String, Object?>> artifacts, {
    Set<String> failed = const <String>{},
  }) {
    projectAtomicJson(store.runFile(id), <String, Object?>{
      'id': id,
      'status': failed.isEmpty ? 'succeeded' : 'failed',
      'jobs': <Map<String, Object?>>[
        for (Map<String, Object?> item in artifacts)
          <String, Object?>{
            'key': '${item['project']}:${item['target']}',
            'status': failed.contains(item['target']) ? 'failed' : 'succeeded',
            'artifacts': <Map<String, Object?>>[item],
          },
      ],
    });
  }

  /// The resource pack zips of target `adapt:pack`, one per Minecraft family.
  Future<List<Map<String, Object?>>> packs(
    String run, {
    String version = '3.0.0',
  }) async => <Map<String, Object?>>[
    for ((String, String) family in <(String, String)>[
      ('26.x', '26.1-26.3'),
      ('1.21.1', '1.21.1'),
    ])
      <String, Object?>{
        ...await artifact(
          run,
          'adapt',
          'pack',
          filename: 'Adapt Pack v$version [${family.$1}].zip',
          contents: 'pack $version ${family.$1}',
          versions: <String>[family.$2],
        ),
        'type': 'resourcepack',
        'platforms': <String>[],
      },
  ];

  /// Run [id] with one job per target, holding all of that target's
  /// [artifacts].
  void saveJobs(String id, List<Map<String, Object?>> artifacts) {
    Map<String, List<Map<String, Object?>>> jobs =
        <String, List<Map<String, Object?>>>{};
    for (Map<String, Object?> item in artifacts) {
      jobs
          .putIfAbsent(
            '${item['project']}:${item['target']}',
            () => <Map<String, Object?>>[],
          )
          .add(item);
    }
    projectAtomicJson(store.runFile(id), <String, Object?>{
      'id': id,
      'status': 'succeeded',
      'jobs': <Map<String, Object?>>[
        for (MapEntry<String, List<Map<String, Object?>>> job in jobs.entries)
          <String, Object?>{
            'key': job.key,
            'status': 'succeeded',
            'artifacts': job.value,
          },
      ],
    });
  }

  List<String> filesIn(Directory directory) =>
      directory
          .listSync()
          .whereType<File>()
          .map((File file) => p.basename(file.path))
          .where((String name) => !name.startsWith('.'))
          .toList()
        ..sort();

  Future<void> configure({String? platform, String? minecraft}) =>
      deployment.configure(
        'exports',
        path: destination.path,
        platform: platform,
        minecraft: minecraft,
      );

  test('listing an empty catalog creates no directories or output', () {
    expect(deployment.destinations(), isEmpty);
    expect(store.directory.existsSync(), isFalse);
    expect(destination.existsSync(), isFalse);
  });

  test(
    'listing returns saved locations without touching their directories',
    () async {
      await deployment.configure(
        'z-export',
        path: destination.path,
        platform: 'fabric',
        minecraft: '26.3',
      );
      await deployment.configure('a-export', path: p.join(root.path, 'other'));
      String saved = store.destinationsFile.readAsStringSync();
      List<Map<String, Object?>> locations = deployment.destinations();
      expect(
        locations.map((Map<String, Object?> item) => item['name']),
        <String>['a-export', 'z-export'],
      );
      expect(locations.last['path'], destination.path);
      expect(locations.last['platform'], 'fabric');
      expect(locations.last['minecraft'], '26.3');
      expect(store.destinationsFile.readAsStringSync(), saved);
      expect(destination.existsSync(), isFalse);
      expect(Directory(p.join(root.path, 'other')).existsSync(), isFalse);
    },
  );

  test(
    'removing configuration leaves deployed jars and ownership unchanged',
    () async {
      saveRun('one', <Map<String, Object?>>[
        await artifact('one', 'iris', 'bukkit'),
      ]);
      await configure();
      await deployment.configure('other', path: p.join(root.path, 'other'));
      await deployment.deploy('one', 'exports');
      Map<String, List<int>> before = <String, List<int>>{
        for (File file in destination.listSync().whereType<File>())
          p.basename(file.path): file.readAsBytesSync(),
      };
      Map<String, Object?> removed = await deployment.remove('exports');
      expect(removed['name'], 'exports');
      expect(
        deployment.destinations().map(
          (Map<String, Object?> item) => item['name'],
        ),
        <String>['other'],
      );
      expect(<String, List<int>>{
        for (File file in destination.listSync().whereType<File>())
          p.basename(file.path): file.readAsBytesSync(),
      }, before);
    },
  );

  test(
    'removing a location does not resolve its changed output path',
    () async {
      await configure();
      File destinationFile = File(destination.path)
        ..writeAsStringSync('unrelated');
      await deployment.remove('exports');
      expect(destinationFile.readAsStringSync(), 'unrelated');
      expect(deployment.destinations(), isEmpty);
    },
  );

  test(
    'unknown removals and invalid edits preserve saved configuration',
    () async {
      await configure(platform: 'plugin', minecraft: '26.3');
      String saved = store.destinationsFile.readAsStringSync();
      await expectLater(deployment.remove('missing'), throwsFormatException);
      await expectLater(
        deployment.configure(
          'exports',
          path: destination.path,
          platform: 'invalid',
        ),
        throwsFormatException,
      );
      await expectLater(
        deployment.configure('exports', dropins: true, platform: 'fabric'),
        throwsFormatException,
      );
      File invalid = File(p.join(root.path, 'file'))
        ..writeAsStringSync('untouched');
      await expectLater(
        deployment.configure('exports', path: invalid.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(store.destinationsFile.readAsStringSync(), saved);
      expect(invalid.readAsStringSync(), 'untouched');
      expect(destination.existsSync(), isFalse);
    },
  );

  test(
    'concurrent remove and configure preserve unrelated destination updates',
    () async {
      await configure();
      await Future.wait(<Future<Map<String, Object?>>>[
        deployment.remove('exports'),
        ProjectDeployment(
          store,
        ).configure('other', path: p.join(root.path, 'other')),
      ]);
      expect(
        deployment.destinations().map(
          (Map<String, Object?> item) => item['name'],
        ),
        <String>['other'],
      );
    },
  );

  test(
    'preview verifies selection without creating destination files',
    () async {
      saveRun('one', <Map<String, Object?>>[
        await artifact('one', 'iris', 'bukkit'),
      ]);
      await configure();
      Map<String, Object?> result = await deployment.deploy(
        'one',
        'exports',
        preview: true,
      );
      expect(result['preview'], isTrue);
      expect((result['actions'] as List<Object?>).length, 1);
      expect(destination.existsSync(), isFalse);
    },
  );

  test(
    'only successful runtime artifacts deploy and unmanaged jars remain',
    () async {
      saveRun(
        'one',
        <Map<String, Object?>>[
          await artifact('one', 'iris', 'bukkit'),
          await artifact('one', 'iris', 'api', role: 'api'),
          await artifact('one', 'bad', 'failed'),
        ],
        failed: <String>{'failed'},
      );
      destination.createSync();
      File unrelated = File(p.join(destination.path, 'unrelated.jar'))
        ..writeAsStringSync('untouched');
      await configure();
      await deployment.deploy('one', 'exports');
      expect(
        File(p.join(destination.path, 'iris-bukkit.jar')).readAsStringSync(),
        'jar',
      );
      expect(
        File(p.join(destination.path, 'iris-api.jar')).existsSync(),
        isFalse,
      );
      expect(
        File(p.join(destination.path, 'bad-failed.jar')).existsSync(),
        isFalse,
      );
      expect(unrelated.readAsStringSync(), 'untouched');
    },
  );

  test('artifacts replaced by a newer build point at the newer run', () async {
    Map<String, Object?> entry = await artifact('one', 'iris', 'bukkit');
    saveRun('one', <Map<String, Object?>>[entry]);
    File(entry['file'] as String).deleteSync();
    await configure();
    await expectLater(
      deployment.deploy('one', 'exports'),
      throwsA(
        isA<StateError>().having(
          (StateError error) => error.message,
          'message',
          'A newer build of iris:bukkit replaced the artifacts of one; deploy the newer run',
        ),
      ),
    );
  });

  test('artifact source hash changes fail before output writes', () async {
    Map<String, Object?> entry = await artifact('one', 'iris', 'bukkit');
    saveRun('one', <Map<String, Object?>>[entry]);
    File(entry['file'] as String).writeAsStringSync('changed');
    await configure();
    await expectLater(deployment.deploy('one', 'exports'), throwsStateError);
    expect(
      File(p.join(destination.path, 'iris-bukkit.jar')).existsSync(),
      isFalse,
    );
  });

  test(
    'replacement removes only matching managed target and preserves others',
    () async {
      saveRun('one', <Map<String, Object?>>[
        await artifact('one', 'iris', 'bukkit', filename: 'iris-old.jar'),
        await artifact('one', 'gloss', 'bukkit'),
      ]);
      await configure();
      await deployment.deploy('one', 'exports');
      saveRun('two', <Map<String, Object?>>[
        await artifact(
          'two',
          'iris',
          'bukkit',
          filename: 'iris-new.jar',
          contents: 'new',
        ),
      ]);
      await deployment.deploy('two', 'exports');
      expect(
        File(p.join(destination.path, 'iris-old.jar')).existsSync(),
        isFalse,
      );
      expect(
        File(p.join(destination.path, 'iris-new.jar')).readAsStringSync(),
        'new',
      );
      expect(
        File(p.join(destination.path, 'gloss-bukkit.jar')).readAsStringSync(),
        'jar',
      );
    },
  );

  test('an edited jar in a build folder is replaced and reported', () async {
    saveRun('one', <Map<String, Object?>>[
      await artifact('one', 'iris', 'bukkit'),
    ]);
    await configure();
    await deployment.deploy('one', 'exports');
    File output = File(p.join(destination.path, 'iris-bukkit.jar'))
      ..writeAsStringSync('user edit');
    Map<String, Object?> result = await deployment.deploy('one', 'exports');
    expect(output.readAsStringSync(), 'jar');
    expect(
      projectObject((result['actions'] as List<Object?>).single)['edited'],
      isTrue,
    );
    Map<String, Object?> again = await deployment.deploy('one', 'exports');
    expect(
      projectObject((again['actions'] as List<Object?>).single)['edited'],
      isNull,
    );
  });

  test(
    'staging stays outside the export and retains sibling ownership',
    () async {
      saveRun('one', <Map<String, Object?>>[
        await artifact('one', 'iris', 'fabric', contents: 'old'),
        await artifact('one', 'iris', 'forge', contents: 'sibling'),
      ]);
      await configure();
      await deployment.deploy('one', 'exports');
      saveRun('two', <Map<String, Object?>>[
        await artifact('two', 'iris', 'fabric', contents: 'new'),
      ]);
      Set<String> stages = <String>{};
      ProjectDeployment observed = ProjectDeployment(
        store,
        moveFile: (File source, String target) {
          String temporary = p.isWithin(destination.path, source.path)
              ? target
              : source.path;
          expect(p.isWithin(destination.path, temporary), isFalse);
          stages.add(p.dirname(temporary));
          moveProjectFile(source, target);
        },
      );
      await observed.deploy('two', 'exports');
      expect(stages, hasLength(1));
      expect(Directory(stages.single).existsSync(), isFalse);
      expect(
        File(p.join(destination.path, 'iris-fabric.jar')).readAsStringSync(),
        'new',
      );
      expect(
        File(p.join(destination.path, 'iris-forge.jar')).readAsStringSync(),
        'sibling',
      );
      List<Map<String, Object?>> entries =
          (projectReadJson(
                    File(
                      p.join(
                        destination.path,
                        '.multiplexor-project-artifacts.json',
                      ),
                    ),
                  )['artifacts']
                  as List<Object?>)
              .map(projectObject)
              .toList();
      expect(entries, hasLength(2));
      expect(
        entries.map((Map<String, Object?> entry) => entry['target']),
        unorderedEquals(<String>['fabric', 'forge']),
      );
    },
  );

  test('unmanaged filename collision is never overwritten', () async {
    saveRun('one', <Map<String, Object?>>[
      await artifact('one', 'iris', 'bukkit'),
    ]);
    destination.createSync();
    File output = File(p.join(destination.path, 'iris-bukkit.jar'))
      ..writeAsStringSync('unmanaged');
    await configure();
    await expectLater(deployment.deploy('one', 'exports'), throwsStateError);
    expect(output.readAsStringSync(), 'unmanaged');
  });

  test('failed manifest commit restores jars and previous manifest', () async {
    saveRun('one', <Map<String, Object?>>[
      await artifact('one', 'iris', 'bukkit', contents: 'old'),
    ]);
    await configure();
    await deployment.deploy('one', 'exports');
    File manifest = File(
      p.join(destination.path, '.multiplexor-project-artifacts.json'),
    );
    String oldManifest = manifest.readAsStringSync();
    saveRun('two', <Map<String, Object?>>[
      await artifact('two', 'iris', 'bukkit', contents: 'new'),
    ]);
    bool failed = false;
    ProjectDeployment failing = ProjectDeployment(
      store,
      moveFile: (File source, String target) {
        if (!failed && source.path.endsWith('manifest.json')) {
          failed = true;
          throw const FileSystemException('Injected manifest failure');
        }
        source.renameSync(target);
      },
    );
    await expectLater(
      failing.deploy('two', 'exports'),
      throwsA(isA<FileSystemException>()),
    );
    expect(failed, isTrue);
    expect(
      File(p.join(destination.path, 'iris-bukkit.jar')).readAsStringSync(),
      'old',
    );
    expect(manifest.readAsStringSync(), oldManifest);
    expect(destination.listSync().whereType<Directory>(), isEmpty);
  });

  test(
    'compatibility uses numeric inclusive ranges and exact platforms',
    () async {
      saveRun('one', <Map<String, Object?>>[
        await artifact(
          'one',
          'iris',
          'plugin',
          versions: <String>['26.2-26.10'],
        ),
        await artifact(
          'one',
          'iris',
          'fabric',
          platform: 'fabric',
          versions: <String>['26.3'],
        ),
      ]);
      await configure(platform: 'plugin', minecraft: '26.10');
      Map<String, Object?> result = await deployment.deploy('one', 'exports');
      expect((result['skipped'] as List<Object?>).length, 1);
      expect(
        File(p.join(destination.path, 'iris-plugin.jar')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(destination.path, 'iris-fabric.jar')).existsSync(),
        isFalse,
      );
      await configure(platform: 'plugin', minecraft: '26.11');
      await expectLater(
        deployment.deploy('one', 'exports', targets: <String>['iris:plugin']),
        throwsStateError,
      );
    },
  );

  test(
    'dropins require exact compatibility and reject duplicate project variants',
    () async {
      await expectLater(
        deployment.configure('shared', dropins: true, platform: 'plugin'),
        throwsFormatException,
      );
      await deployment.configure(
        'shared',
        dropins: true,
        platform: 'plugin',
        minecraft: '26.3',
      );
      saveRun('one', <Map<String, Object?>>[
        await artifact('one', 'iris', 'first'),
        await artifact('one', 'iris', 'second'),
      ]);
      await expectLater(deployment.deploy('one', 'shared'), throwsStateError);
      Map<String, Object?> result = await deployment.deploy(
        'one',
        'shared',
        targets: <String>['iris:first'],
      );
      expect((result['actions'] as List<Object?>).length, 1);
    },
  );

  test('dropins keep one project filename across artifact versions', () async {
    Map<String, Object?> configured = await deployment.configure(
      'shared',
      dropins: true,
      platform: 'plugin',
      minecraft: '26.3',
    );
    Directory shared = Directory(configured['path'] as String);
    for (String version in <String>['v1', 'v2']) {
      saveRun(version, <Map<String, Object?>>[
        await artifact(
          version,
          'iris',
          'bukkit',
          filename: 'iris-$version.jar',
          contents: version,
        ),
      ]);
      Map<String, Object?> result = await deployment.deploy(version, 'shared');
      expect(File(p.join(shared.path, 'iris.jar')).readAsStringSync(), version);
      expect(
        shared
            .listSync()
            .whereType<File>()
            .map((File file) => p.basename(file.path))
            .where((String name) => name.endsWith('.jar')),
        <String>['iris.jar'],
      );
      Map<String, Object?> action = projectObject(
        (result['actions'] as List<Object?>).single,
      );
      expect(action['file'], 'iris.jar');
      expect(action['action'], version == 'v1' ? 'install' : 'replace');
      Map<String, Object?> manifest = projectReadJson(
        File(p.join(shared.path, '.multiplexor-project-artifacts.json')),
      );
      Map<String, Object?> owned = projectObject(
        (manifest['artifacts'] as List<Object?>).single,
      );
      expect(owned['file'], 'iris.jar');
      expect(owned['runId'], version);
    }
  });

  test(
    'dropins preserve the existing managed filename for a project',
    () async {
      Map<String, Object?> configured = await deployment.configure(
        'shared',
        dropins: true,
        platform: 'plugin',
        minecraft: '26.3',
      );
      Directory shared = Directory(configured['path'] as String);
      File previous = File(p.join(shared.path, 'Iris.jar'))
        ..writeAsStringSync('previous');
      File manifest = File(
        p.join(shared.path, '.multiplexor-project-artifacts.json'),
      );
      projectAtomicJson(manifest, <String, Object?>{
        'schema': 1,
        'artifacts': <Map<String, Object?>>[
          <String, Object?>{
            'file': 'Iris.jar',
            'sha256': await projectFileHash(previous),
            'size': previous.lengthSync(),
            'project': 'iris',
            'target': 'first',
            'runId': 'previous',
          },
        ],
      });
      saveRun('current', <Map<String, Object?>>[
        await artifact(
          'current',
          'iris',
          'second',
          filename: 'iris-v2.jar',
          contents: 'current',
        ),
      ]);
      Map<String, Object?> result = await deployment.deploy(
        'current',
        'shared',
      );
      expect(previous.readAsStringSync(), 'current');
      expect(
        shared
            .listSync()
            .whereType<File>()
            .map((File file) => p.basename(file.path))
            .where((String name) => name.endsWith('.jar')),
        <String>['Iris.jar'],
      );
      expect(
        projectObject((result['actions'] as List<Object?>).single)['file'],
        'Iris.jar',
      );
      Map<String, Object?> owned = projectObject(
        (projectReadJson(manifest)['artifacts'] as List<Object?>).single,
      );
      expect(owned['file'], 'Iris.jar');
      expect(owned['target'], 'second');
      expect(owned['runId'], 'current');
    },
  );

  test('source links and paths outside the run are rejected', () async {
    Map<String, Object?> entry = await artifact('one', 'iris', 'bukkit');
    File source = File(entry['file'] as String);
    File outside = File(p.join(root.path, 'outside.jar'))
      ..writeAsStringSync('jar');
    source.deleteSync();
    Link(source.path).createSync(outside.path);
    saveRun('one', <Map<String, Object?>>[entry]);
    await configure();
    await expectLater(
      deployment.deploy('one', 'exports'),
      throwsA(isA<FileSystemException>()),
    );
    entry['file'] = outside.path;
    saveRun('one', <Map<String, Object?>>[entry]);
    await expectLater(
      deployment.deploy('one', 'exports'),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('destination links and ownership traversal are rejected', () async {
    Directory real = Directory(p.join(root.path, 'real'))..createSync();
    Link(destination.path).createSync(real.path);
    await expectLater(configure(), throwsA(isA<FileSystemException>()));
    Link(destination.path).deleteSync();
    destination.createSync();
    await configure();
    saveRun('one', <Map<String, Object?>>[
      await artifact('one', 'iris', 'bukkit'),
    ]);
    projectAtomicJson(
      File(p.join(destination.path, '.multiplexor-project-artifacts.json')),
      <String, Object?>{
        'schema': 1,
        'artifacts': <Map<String, Object?>>[
          <String, Object?>{
            'file': '../escape.jar',
            'project': 'iris',
            'target': 'bukkit',
            'sha256': '0' * 64,
          },
        ],
      },
    );
    await expectLater(
      deployment.deploy('one', 'exports'),
      throwsFormatException,
    );
  });

  test(
    'stopped instance accepts matching jars and running instance refuses them',
    () async {
      Directory instance = Directory(
        p.join(root.path, 'consumers', 'plugin-consumers', 'instances', 'demo'),
      )..createSync(recursive: true);
      File(
        p.join(instance.path, '.server-source'),
      ).writeAsStringSync('type=paper\nmc=26.3\n');
      await deployment.configure(
        'server',
        instance: 'demo',
        platform: 'plugin',
      );
      saveRun('one', <Map<String, Object?>>[
        await artifact('one', 'iris', 'bukkit'),
      ]);
      await deployment.deploy('one', 'server');
      expect(
        File(p.join(instance.path, 'plugins', 'iris-bukkit.jar')).existsSync(),
        isTrue,
      );
      // A pending in-game restart is not stopped; no tmux server is needed.
      File restartPending = File(
        p.join(
          root.path,
          'consumers',
          'plugin-consumers',
          'state',
          'runtime',
          'demo.restart-pending',
        ),
      );
      restartPending.parent.createSync(recursive: true);
      restartPending.writeAsStringSync('pending\n');
      await expectLater(deployment.deploy('one', 'server'), throwsStateError);
    },
  );

  test('an edited jar in a server instance blocks replacement', () async {
    Directory instance = Directory(
      p.join(root.path, 'consumers', 'plugin-consumers', 'instances', 'demo'),
    )..createSync(recursive: true);
    File(
      p.join(instance.path, '.server-source'),
    ).writeAsStringSync('type=paper\nmc=26.3\n');
    await deployment.configure('server', instance: 'demo', platform: 'plugin');
    saveRun('one', <Map<String, Object?>>[
      await artifact('one', 'iris', 'bukkit'),
    ]);
    await deployment.deploy('one', 'server');
    File output = File(p.join(instance.path, 'plugins', 'iris-bukkit.jar'))
      ..writeAsStringSync('user edit');
    await expectLater(deployment.deploy('one', 'server'), throwsStateError);
    expect(output.readAsStringSync(), 'user edit');
  });

  test(
    'identical filenames from different projects fail before deployment',
    () async {
      saveRun('one', <Map<String, Object?>>[
        await artifact('one', 'iris', 'bukkit', filename: 'distribution.jar'),
        await artifact('one', 'gloss', 'bukkit', filename: 'distribution.jar'),
      ]);
      await configure();
      await expectLater(deployment.deploy('one', 'exports'), throwsStateError);
      expect(
        File(p.join(destination.path, 'distribution.jar')).existsSync(),
        isFalse,
      );
    },
  );

  test(
    'instance destination resolves its platform and refuses locked instances',
    () async {
      Directory instance = Directory(
        p.join(root.path, 'consumers', 'plugin-consumers', 'instances', 'demo'),
      )..createSync(recursive: true);
      File source = File(p.join(instance.path, '.server-source'))
        ..writeAsStringSync('type=paper\nmc=26.3\nlocked=true\n');
      Map<String, Object?> configured = await deployment.configure(
        'server',
        instance: 'demo',
        platform: 'plugin',
      );
      expect(configured['path'], p.join(instance.path, 'plugins'));
      saveRun('one', <Map<String, Object?>>[
        await artifact('one', 'iris', 'bukkit'),
      ]);
      await expectLater(deployment.deploy('one', 'server'), throwsStateError);
      source.writeAsStringSync('type=paper\nmc=26.2\n');
      await expectLater(deployment.deploy('one', 'server'), throwsStateError);
    },
  );

  test('auto delivery can be turned off and survives later edits', () async {
    await deployment.configure('exports', path: destination.path, auto: false);
    expect(deployment.destinations().single['auto'], isFalse);
    await deployment.configure(
      'exports',
      path: destination.path,
      minecraft: '26.3',
    );
    expect(deployment.destinations().single['auto'], isFalse);
    await deployment.configure('exports', path: destination.path, auto: true);
    expect(deployment.destinations().single['auto'], isTrue);
  });

  test('the last good jars deliver without naming a run', () async {
    File built = File(p.join(root.path, 'built', 'iris-4.0.jar'))
      ..createSync(recursive: true)
      ..writeAsStringSync('kept');
    await store.retainArtifacts(
      'iris',
      'bukkit',
      runId: 'older',
      fingerprint: 'f',
      artifacts: <Map<String, Object?>>[
        <String, Object?>{
          'source': built.path,
          'role': 'runtime',
          'project': 'iris',
          'target': 'bukkit',
          'platforms': <String>['plugin'],
          'minecraftVersions': <String>['26.3'],
        },
      ],
    );
    await configure();
    Map<String, Object?> preview = await deployment.deploy(
      null,
      'exports',
      targets: <String>['iris:bukkit'],
      preview: true,
    );
    expect(destination.existsSync(), isFalse);
    expect(
      (preview['actions'] as List<Object?>).map(
        (Object? item) => (item! as Map<String, Object?>)['file'],
      ),
      <String>['iris-4.0.jar'],
    );
    await deployment.deploy(null, 'exports', targets: <String>['iris:bukkit']);
    expect(
      File(p.join(destination.path, 'iris-4.0.jar')).readAsStringSync(),
      'kept',
    );
    Map<String, Object?> manifest = projectReadJson(
      File(p.join(destination.path, '.multiplexor-project-artifacts.json')),
    );
    expect(
      projectObject((manifest['artifacts'] as List<Object?>).single)['runId'],
      'older',
    );
    await expectLater(
      deployment.deploy(null, 'exports', targets: <String>['iris:fabric']),
      throwsStateError,
    );
  });

  test(
    'resource packs deliver to a folder and replace their older zips',
    () async {
      saveJobs('one', <Map<String, Object?>>[
        await artifact('one', 'adapt', 'bukkit'),
        ...await packs('one'),
      ]);
      await configure();
      Map<String, Object?> result = await deployment.deploy('one', 'exports');
      expect(
        (result['actions'] as List<Object?>).map(
          (Object? item) => projectObject(item)['action'],
        ),
        <String>['install', 'install', 'install'],
      );
      expect(filesIn(destination), <String>[
        'Adapt Pack v3.0.0 [1.21.1].zip',
        'Adapt Pack v3.0.0 [26.x].zip',
        'adapt-bukkit.jar',
      ]);
      Map<String, String?> owned = <String, String?>{
        for (Object? entry
            in projectReadJson(
                  File(
                    p.join(
                      destination.path,
                      '.multiplexor-project-artifacts.json',
                    ),
                  ),
                )['artifacts']
                as List<Object?>)
          projectObject(entry)['file'] as String:
              projectObject(entry)['type'] as String?,
      };
      expect(owned, <String, String?>{
        'adapt-bukkit.jar': null,
        'Adapt Pack v3.0.0 [26.x].zip': 'resourcepack',
        'Adapt Pack v3.0.0 [1.21.1].zip': 'resourcepack',
      });
      saveJobs('two', await packs('two', version: '3.0.1'));
      await deployment.deploy('two', 'exports');
      expect(filesIn(destination), <String>[
        'Adapt Pack v3.0.1 [1.21.1].zip',
        'Adapt Pack v3.0.1 [26.x].zip',
        'adapt-bukkit.jar',
      ]);
    },
  );

  test('a folder with a version filter takes only the matching pack', () async {
    saveJobs('one', await packs('one'));
    await configure(minecraft: '26.3');
    await deployment.deploy('one', 'exports');
    expect(filesIn(destination), <String>['Adapt Pack v3.0.0 [26.x].zip']);
  });

  test('a folder with a platform filter takes no packs', () async {
    saveJobs('one', <Map<String, Object?>>[
      await artifact('one', 'adapt', 'bukkit'),
      ...await packs('one'),
    ]);
    await configure(platform: 'plugin');
    await deployment.deploy('one', 'exports');
    expect(filesIn(destination), <String>['adapt-bukkit.jar']);
  });

  test('resource packs never reach a server instance or dropins', () async {
    Directory instance = Directory(
      p.join(root.path, 'consumers', 'plugin-consumers', 'instances', 'demo'),
    )..createSync(recursive: true);
    File(
      p.join(instance.path, '.server-source'),
    ).writeAsStringSync('type=paper\nmc=26.3\n');
    await deployment.configure('server', instance: 'demo');
    Map<String, Object?> dropins = await deployment.configure(
      'shared',
      dropins: true,
      platform: 'plugin',
      minecraft: '26.3',
    );
    saveJobs('one', <Map<String, Object?>>[
      await artifact('one', 'adapt', 'bukkit'),
      ...await packs('one'),
    ]);
    Map<String, Object?> result = await deployment.deploy('one', 'server');
    expect(filesIn(Directory(p.join(instance.path, 'plugins'))), <String>[
      'adapt-bukkit.jar',
    ]);
    expect(
      (result['skipped'] as List<Object?>).map(
        (Object? item) => projectObject(item)['reason'],
      ),
      <String>['incompatible', 'incompatible'],
    );
    saveJobs('two', await packs('two'));
    for (String name in <String>['server', 'shared']) {
      await expectLater(
        deployment.deploy('two', name),
        throwsA(
          isA<StateError>().having(
            (StateError error) => error.message,
            'message',
            'No successful compatible runtime artifacts selected',
          ),
        ),
      );
      expect(
        await deployment.deploy(
          'two',
          name,
          targets: <String>['adapt:pack'],
          automatic: true,
        ),
        containsPair('status', 'skipped'),
      );
    }
    expect(
      Directory(dropins['path'] as String).existsSync()
          ? filesIn(Directory(dropins['path'] as String))
          : <String>[],
      isEmpty,
    );
  });

  test('a file without the extension of its type fails clearly', () async {
    saveRun('one', <Map<String, Object?>>[
      await artifact('one', 'adapt', 'bukkit', filename: 'adapt.zip'),
    ]);
    await configure();
    await expectLater(
      deployment.deploy('one', 'exports'),
      throwsA(
        isA<FormatException>().having(
          (FormatException error) => error.message,
          'message',
          'Invalid deployment jar filename: adapt.zip',
        ),
      ),
    );
    saveRun('two', <Map<String, Object?>>[
      <String, Object?>{
        ...await artifact('two', 'adapt', 'pack', filename: 'pack.jar'),
        'type': 'resourcepack',
        'platforms': <String>[],
      },
    ]);
    await expectLater(
      deployment.deploy('two', 'exports'),
      throwsA(
        isA<FormatException>().having(
          (FormatException error) => error.message,
          'message',
          'Invalid deployment resource pack filename: pack.jar',
        ),
      ),
    );
    expect(
      destination.existsSync() ? filesIn(destination) : <String>[],
      isEmpty,
    );
  });

  group('remote destinations', () {
    late FakeProjectRemote remote;
    late ProjectDeployment panel;
    setUp(() {
      remote = FakeProjectRemote();
      panel = ProjectDeployment(store, remote: remote);
    });

    test(
      'resolve the server once and default the folder by platform',
      () async {
        Map<String, Object?> plugin = await panel.configure(
          'panel',
          remoteServer: 'Survival',
          platform: 'plugin',
          minecraft: '26.3',
        );
        expect(plugin, <String, Object?>{
          'name': 'panel',
          'kind': 'remote',
          'platform': 'plugin',
          'minecraft': '26.3',
          'connection': 'main',
          'server': 'a1b2c3d4',
          'serverName': 'Survival',
          'directory': 'plugins',
          'restart': false,
          'auto': true,
        });
        Map<String, Object?> mods = await panel.configure(
          'modded',
          remoteServer: 'a1b2c3d4',
          connection: 'main',
          platform: 'fabric',
          minecraft: '26.3',
          restart: true,
        );
        expect(mods['directory'], 'mods');
        expect(mods['restart'], isTrue);
        expect(remote.resolved, <String>['Survival', 'a1b2c3d4']);
        await expectLater(
          panel.configure(
            'nover',
            remoteServer: 'Survival',
            platform: 'plugin',
          ),
          throwsFormatException,
        );
      },
    );

    test('explain how to add a connection when none exists', () async {
      remote.saved = <ProjectRemoteConnection>[];
      await expectLater(
        panel.configure(
          'panel',
          remoteServer: 'Survival',
          platform: 'plugin',
          minecraft: '26.3',
        ),
        throwsA(
          isA<FormatException>().having(
            (FormatException error) => error.message,
            'message',
            contains('remote connect'),
          ),
        ),
      );
      expect(panel.destinations(), isEmpty);
    });

    test(
      'preview lists uploads and delivery uploads the matching jars',
      () async {
        await panel.configure(
          'panel',
          remoteServer: 'Survival',
          platform: 'plugin',
          minecraft: '26.3',
          restart: true,
        );
        saveRun('one', <Map<String, Object?>>[
          await artifact('one', 'iris', 'bukkit'),
          await artifact('one', 'iris', 'fabric', platform: 'fabric'),
        ]);
        Map<String, Object?> preview = await panel.deploy(
          'one',
          'panel',
          preview: true,
        );
        expect(remote.uploads, isEmpty);
        expect(preview['actions'], <Map<String, Object?>>[
          <String, Object?>{
            'action': 'upload',
            'file': 'iris-bukkit.jar',
            'project': 'iris',
            'target': 'bukkit',
          },
        ]);
        expect(preview['server'], 'Survival');
        expect((preview['skipped'] as List<Object?>), hasLength(1));
        Map<String, Object?> result = await panel.deploy('one', 'panel');
        FakeUpload upload = remote.uploads.single;
        expect(upload.server, 'a1b2c3d4');
        expect(upload.directory, '/plugins');
        expect(upload.restart, isTrue);
        expect(upload.jars.map((File jar) => p.basename(jar.path)), <String>[
          'iris-bukkit.jar',
        ]);
        expect(result['uploaded'], <String>['iris-bukkit.jar']);
        expect(result['replaced'], <String>['iris-old.jar']);
        expect(result['restarted'], isTrue);
      },
    );

    test('resource packs are never uploaded', () async {
      await panel.configure(
        'panel',
        remoteServer: 'Survival',
        platform: 'plugin',
        minecraft: '26.3',
      );
      saveJobs('one', <Map<String, Object?>>[
        await artifact('one', 'adapt', 'bukkit'),
        ...await packs('one'),
      ]);
      await panel.deploy('one', 'panel');
      expect(
        remote.uploads.single.jars.map((File jar) => p.basename(jar.path)),
        <String>['adapt-bukkit.jar'],
      );
      saveJobs('two', await packs('two'));
      await expectLater(panel.deploy('two', 'panel'), throwsStateError);
      expect(remote.uploads, hasLength(1));
    });

    test('upload failures read as plain panel summaries', () async {
      await panel.configure(
        'panel',
        remoteServer: 'Survival',
        platform: 'plugin',
        minecraft: '26.3',
      );
      saveRun('one', <Map<String, Object?>>[
        await artifact('one', 'iris', 'bukkit'),
      ]);
      remote.failure = const PterodactylNotConnectedException(
        'No API key is saved for main.',
      );
      await expectLater(
        panel.deploy('one', 'panel'),
        throwsA(
          isA<StateError>().having(
            (StateError error) => error.message,
            'message',
            'Upload to Survival failed: no API key saved',
          ),
        ),
      );
    });

    test('an untested jar is named as such in the upload', () async {
      saveRun('one', <Map<String, Object?>>[
        await artifact('one', 'iris', 'bukkit'),
        <String, Object?>{
          ...await artifact('one', 'adapt', 'bukkit'),
          'untested': true,
        },
      ]);
      await panel.configure(
        'panel',
        remoteServer: 'Survival',
        platform: 'plugin',
        minecraft: '26.3',
      );
      Map<String, Object?> result = await panel.deploy('one', 'panel');
      expect(result['untested'], isTrue);
      expect(
        <Object?, Object?>{
          for (Object? action in result['actions'] as List<Object?>)
            projectObject(action)['project']: projectObject(action)['untested'],
        },
        <Object?, Object?>{'iris': null, 'adapt': true},
      );
    });
  });
}

class _TestStore extends ProjectStore {
  _TestStore(super.workspace);

  @override
  Directory runWork(String id) => Directory(p.join(workspace, 'work', id));

  @override
  Directory artifactDirectory(
    String project,
    String target, {
    String source = '',
  }) => Directory(
    p.join(
      workspace,
      'work',
      'artifacts',
      projectSourceFolder(project, source),
      target,
    ),
  );
}
