import 'dart:io';

import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_source.dart';
import 'package:multiplexor/services/projects/project_store.dart';
import 'package:multiplexor/services/projects/project_workspace.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory fixture;
  late ProjectStore store;
  setUp(() {
    fixture = Directory(
      Directory.systemTemp
          .createTempSync('multiplexor-project-workspace-')
          .resolveSymbolicLinksSync(),
    );
    store = ProjectStore(p.join(fixture.path, 'workspace'));
  });
  tearDown(() {
    if (store.workDirectory.existsSync()) {
      store.workDirectory.deleteSync(recursive: true);
    }
    fixture.deleteSync(recursive: true);
  });

  Map<String, String> environment = <String, String>{...Platform.environment}
    ..remove('GIT_CONFIG_COUNT');

  String git(String directory, List<String> arguments) {
    ProcessResult result = Process.runSync(
      'git',
      <String>[
        '-c',
        'user.name=Test',
        '-c',
        'user.email=test@example.invalid',
        '-c',
        'commit.gpgsign=false',
        '-c',
        'tag.gpgsign=false',
        ...arguments,
      ],
      workingDirectory: directory,
      environment: environment,
      includeParentEnvironment: false,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return '${result.stdout}'.trim();
  }

  Directory source(String name) {
    Directory directory = Directory(p.join(fixture.path, 'sources', name))
      ..createSync(recursive: true);
    File(p.join(directory.path, 'src', 'Main.java'))
      ..createSync(recursive: true)
      ..writeAsStringSync(name);
    return directory;
  }

  Future<ProjectSourceTree> index(Directory directory) =>
      indexProjectSources(directory.path);

  test(
    'workspaces keep build output and drop sources no longer used',
    () async {
      Directory app = source('app');
      Directory lib = source('lib');
      ProjectWorkspace workspace = ProjectWorkspace(store, 'app', 'one');
      await workspace.sync(<String, ProjectSourceTree>{
        'app': await index(app),
        'lib': await index(lib),
      });
      File output = File(p.join(workspace.tree, 'app', 'build', 'out.jar'))
        ..createSync(recursive: true)
        ..writeAsStringSync('output');
      expect(
        File(p.join(workspace.tree, 'lib', 'src', 'Main.java')).existsSync(),
        isTrue,
      );
      File(p.join(app.path, 'src', 'Main.java')).writeAsStringSync('edited');
      await workspace.sync(<String, ProjectSourceTree>{
        'app': await index(app),
      });
      expect(output.readAsStringSync(), 'output');
      expect(
        File(
          p.join(workspace.tree, 'app', 'src', 'Main.java'),
        ).readAsStringSync(),
        'edited',
      );
      expect(Directory(p.join(workspace.tree, 'lib')).existsSync(), isFalse);
    },
  );

  test('files a failed sync installed are removed once deleted', () async {
    Directory app = source('app');
    ProjectWorkspace workspace = ProjectWorkspace(store, 'app', 'one');
    await workspace.sync(<String, ProjectSourceTree>{'app': await index(app)});
    File added = File(p.join(app.path, 'src', 'Added.java'))
      ..writeAsStringSync('added');
    File main = File(p.join(app.path, 'src', 'Main.java'))
      ..writeAsStringSync('captured');
    ProjectSourceTree captured = await index(app);
    main.writeAsStringSync('edited after capture');
    await expectLater(
      workspace.sync(<String, ProjectSourceTree>{'app': captured}),
      throwsA(isA<FileSystemException>()),
    );
    File copy = File(p.join(workspace.tree, 'app', 'src', 'Added.java'));
    expect(copy.existsSync(), isTrue);
    added.deleteSync();
    await workspace.sync(<String, ProjectSourceTree>{'app': await index(app)});
    expect(copy.existsSync(), isFalse);
    expect(
      File(
        p.join(workspace.tree, 'app', 'src', 'Main.java'),
      ).readAsStringSync(),
      'edited after capture',
    );
  });

  test('git history follows the source without writing to it', () async {
    Directory app = source('app');
    git(app.path, <String>['init', '-q']);
    git(app.path, <String>['add', '.']);
    git(app.path, <String>['commit', '-q', '-m', 'first']);
    git(app.path, <String>['tag', 'api-1.0.0']);
    File(p.join(app.path, 'src', 'Main.java')).writeAsStringSync('dirty');
    String before = _snapshot(Directory(p.join(app.path, '.git')));
    String? head = await projectGitHead(app.path);
    expect(head, git(app.path, <String>['rev-parse', 'HEAD']));
    ProjectWorkspace workspace = ProjectWorkspace(store, 'app', 'one');
    await workspace.sync(<String, ProjectSourceTree>{'app': await index(app)});
    expect(await workspace.attachGit(app.path, 'app', head!), isNull);
    String copy = p.join(workspace.tree, 'app');
    expect(git(copy, <String>['rev-parse', 'HEAD']), head);
    expect(git(copy, <String>['describe', '--tags']), 'api-1.0.0');
    expect(git(copy, <String>['status', '--porcelain']), 'M src/Main.java');
    expect(
      git(copy, <String>['archive', '--format=tar', 'api-1.0.0', 'src']),
      isNotEmpty,
    );
    expect(_snapshot(Directory(p.join(app.path, '.git'))), before);

    git(app.path, <String>['commit', '-q', '-am', 'second']);
    git(app.path, <String>['tag', 'api-1.1.0']);
    String next = (await projectGitHead(app.path))!;
    await workspace.sync(<String, ProjectSourceTree>{'app': await index(app)});
    expect(await workspace.attachGit(app.path, 'app', next), isNull);
    expect(git(copy, <String>['rev-parse', 'HEAD']), next);
    expect(git(copy, <String>['describe', '--tags']), 'api-1.1.0');
    expect(git(copy, <String>['status', '--porcelain']), isEmpty);
    expect(await projectGitHead(source('plain').path), isNull);
  }, skip: Platform.isWindows);

  test('git history is left alone while the commit and tags match', () async {
    Directory app = source('app');
    git(app.path, <String>['init', '-q']);
    git(app.path, <String>['add', '.']);
    git(app.path, <String>['commit', '-q', '-m', 'first']);
    git(app.path, <String>['tag', 'api-1.0.0']);
    String head = git(app.path, <String>['rev-parse', 'HEAD']);
    ProjectWorkspace workspace = ProjectWorkspace(store, 'app', 'one');
    await workspace.sync(<String, ProjectSourceTree>{'app': await index(app)});
    String copy = p.join(workspace.tree, 'app');
    File fetched = File(p.join(copy, '.git', 'FETCH_HEAD'));
    Future<bool> refetched() async {
      if (fetched.existsSync()) fetched.deleteSync();
      expect(
        await workspace.attachGit(
          app.path,
          'app',
          head,
          tags: await projectTagFingerprint(app.path),
        ),
        isNull,
      );
      expect(git(copy, <String>['rev-parse', 'HEAD']), head);
      expect(git(copy, <String>['status', '--porcelain']), isEmpty);
      return fetched.existsSync();
    }

    expect(await refetched(), isTrue);
    expect(await refetched(), isFalse);

    git(app.path, <String>['tag', 'api-1.1.0']);
    expect(await refetched(), isTrue);
    expect(git(copy, <String>['tag']), 'api-1.0.0\napi-1.1.0');

    git(copy, <String>['tag', 'made-by-a-build']);
    expect(await refetched(), isTrue);
    expect(git(copy, <String>['tag']), 'api-1.0.0\napi-1.1.0');

    git(copy, <String>['commit', '-q', '--allow-empty', '-m', 'stray']);
    expect(await refetched(), isTrue);

    File(p.join(copy, '.git', 'index')).deleteSync();
    expect(await refetched(), isTrue);

    git(app.path, <String>['tag', '-d', 'api-1.0.0']);
    git(app.path, <String>['tag', '-d', 'api-1.1.0']);
    expect(await refetched(), isTrue);
    expect(await refetched(), isFalse);
  }, skip: Platform.isWindows);

  test('sources attach their history at the same time', () async {
    Map<String, String> heads = <String, String>{};
    Map<String, ProjectSourceTree> trees = <String, ProjectSourceTree>{};
    for (String name in <String>['app', 'lib', 'shared']) {
      Directory directory = source(name);
      git(directory.path, <String>['init', '-q']);
      git(directory.path, <String>['add', '.']);
      git(directory.path, <String>['commit', '-q', '-m', name]);
      heads[name] = git(directory.path, <String>['rev-parse', 'HEAD']);
      trees[name] = await index(directory);
    }
    ProjectWorkspace workspace = ProjectWorkspace(store, 'app', 'one');
    await workspace.sync(trees);
    List<String?> notes = await Future.wait<String?>(<Future<String?>>[
      for (MapEntry<String, String> entry in heads.entries)
        workspace.attachGit(
          p.join(fixture.path, 'sources', entry.key),
          entry.key,
          entry.value,
        ),
    ]);
    expect(notes, everyElement(isNull));
    for (MapEntry<String, String> entry in heads.entries) {
      String copy = p.join(workspace.tree, entry.key);
      expect(git(copy, <String>['rev-parse', 'HEAD']), entry.value);
      expect(git(copy, <String>['log', '--format=%s']), entry.key);
    }
    expect(
      workspace.root
          .listSync()
          .map((FileSystemEntity entry) => p.basename(entry.path))
          .where((String name) => name.startsWith('git-clone')),
      isEmpty,
    );
  }, skip: Platform.isWindows);

  test('eviction removes least recently built workspaces first', () async {
    Future<void> built(String target, int minute, int size) async {
      ProjectWorkspace workspace = ProjectWorkspace(store, 'app', target);
      Directory(workspace.tree).createSync(recursive: true);
      workspace.writeState(
        builtAt: DateTime.utc(2026, 1, 1, 0, minute),
        sizeBytes: size,
      );
    }

    await built('oldest', 1, 100);
    await built('older', 2, 100);
    await built('newer', 3, 100);
    await built('newest', 4, 100);
    List<String> evicted = await evictProjectWorkspaces(
      store,
      capBytes: 250,
      floorBytes: 0,
      inUse: <String>{'app/oldest'},
      freeBytes: (_) async => 1 << 40,
    );
    expect(evicted, <String>['app/older', 'app/newer']);
    expect(ProjectWorkspace(store, 'app', 'oldest').root.existsSync(), isTrue);
    expect(ProjectWorkspace(store, 'app', 'older').root.existsSync(), isFalse);
    expect(ProjectWorkspace(store, 'app', 'newest').root.existsSync(), isTrue);

    await built('older', 2, 100);
    evicted = await evictProjectWorkspaces(
      store,
      capBytes: 1 << 40,
      floorBytes: 150,
      freeBytes: (_) async => 0,
    );
    expect(evicted, <String>['app/oldest', 'app/older']);
  });

  test('disk usage counts files in a workspace', () async {
    Directory directory = Directory(p.join(fixture.path, 'usage'))
      ..createSync();
    File(
      p.join(directory.path, 'payload.bin'),
    ).writeAsBytesSync(List<int>.filled(64 * 1024, 1));
    expect(await projectDiskUsage(directory.path), greaterThan(60 * 1024));
    expect(await projectFreeBytes(directory.path), greaterThan(0));
  }, skip: Platform.isWindows);
}

String _snapshot(Directory directory) =>
    (directory
            .listSync(recursive: true, followLinks: false)
            .whereType<File>()
            .map(
              (File file) =>
                  '${file.path}:${file.lengthSync()}:${file.lastModifiedSync().microsecondsSinceEpoch}',
            )
            .toList()
          ..sort())
        .join('\n');
