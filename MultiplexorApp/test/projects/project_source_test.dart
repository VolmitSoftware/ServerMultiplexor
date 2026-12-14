import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/projects/project_build_service.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_model.dart';
import 'package:multiplexor/services/projects/project_source.dart';
import 'package:multiplexor/services/projects/project_store.dart';
import 'package:multiplexor/services/projects/project_worker.dart';
import 'package:multiplexor/services/projects/project_workspace.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory fixture;
  late ProjectStore store;
  late Directory repository;
  setUp(() {
    fixture = Directory(
      Directory.systemTemp
          .createTempSync('multiplexor-project-source-')
          .resolveSymbolicLinksSync(),
    );
    store = ProjectStore(p.join(fixture.path, 'workspace'));
    store.directory.createSync(recursive: true);
    repository = Directory(p.join(fixture.path, 'sources', 'app'))
      ..createSync(recursive: true);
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
        ...arguments,
      ],
      workingDirectory: directory,
      environment: environment,
      includeParentEnvironment: false,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return '${result.stdout}'.trim();
  }

  Map<String, Object?> target(String id, {String artifact = 'build/out.jar'}) =>
      <String, Object?>{
        'id': id,
        'tasks': <String>['assemble'],
        'arguments': <String>[],
        'java': 25,
        'memoryMiB': 512,
        'workers': 1,
        'dependsOn': <String>[],
        'artifacts': <Object?>[
          <String, Object?>{
            'path': artifact,
            'role': 'runtime',
            'platforms': <String>['plugin'],
            'minecraftVersions': <String>[],
          },
        ],
      };

  Map<String, Object?> declaration(List<Map<String, Object?>> targets) =>
      <String, Object?>{
        'schema': 1,
        'id': 'app',
        'name': 'App',
        'sourceDependencies': <String>[],
        'sourceInputs': <String>[],
        'targets': targets,
      };

  /// A wrapper that prints [declared] for the metadata task and otherwise
  /// copies input.txt into every declared artifact.
  String wrapper(Map<String, Object?> declared) {
    List<String> artifacts = <String>[
      for (Object? item in declared['targets'] as List<Object?>)
        for (Object? artifact
            in projectObject(item)['artifacts'] as List<Object?>)
          projectObject(artifact)['path'] as String,
    ];
    return '''#!/bin/sh
for argument in "\$@"; do
  if [ "\$argument" = "multiplexorMetadata" ]; then
    printf '%s\\n' 'MULTIPLEXOR_PROJECT=${jsonEncode(declared)}'
    exit 0
  fi
done
for artifact in ${artifacts.join(' ')}; do
  mkdir -p "\$(dirname "\$artifact")"
  cat input.txt > "\$artifact"
done
''';
  }

  void write(String directory, String input, Map<String, Object?> declared) {
    File(p.join(directory, 'input.txt')).writeAsStringSync(input);
    File(
      p.join(directory, 'targets.json'),
    ).writeAsStringSync(jsonEncode(declared['targets']));
    File gradlew = File(p.join(directory, 'gradlew'))
      ..writeAsStringSync(wrapper(declared));
    Process.runSync('chmod', <String>['755', gradlew.path]);
  }

  /// A repository on `main` with a `release` branch whose input and targets
  /// differ, and a `feature` worktree under `.worktrees`.
  Future<BuildProject> setUpRepository() async {
    Map<String, Object?> declared = declaration(<Map<String, Object?>>[
      target('one'),
    ]);
    write(repository.path, 'main', declared);
    git(repository.path, <String>['init', '-q', '-b', 'main']);
    git(repository.path, <String>['add', '.']);
    git(repository.path, <String>['commit', '-q', '-m', 'main']);
    git(repository.path, <String>['checkout', '-q', '-b', 'release']);
    write(
      repository.path,
      'release',
      declaration(<Map<String, Object?>>[
        target('one', artifact: 'build/release.jar'),
      ]),
    );
    git(repository.path, <String>['commit', '-q', '-am', 'release']);
    git(repository.path, <String>['checkout', '-q', 'main']);
    git(repository.path, <String>[
      'worktree',
      'add',
      '-q',
      '-b',
      'feature',
      p.join(repository.path, '.worktrees', 'feature'),
    ]);
    File(
      p.join(repository.path, '.worktrees', 'feature', 'input.txt'),
    ).writeAsStringSync('feature uncommitted');
    BuildProject project = BuildProject.fromJson(<String, Object?>{
      ...declared,
      'sourceRoot': p.join(fixture.path, 'sources'),
      'relativePath': 'app',
      'definitionHash': (await indexProjectSources(
        repository.path,
      )).definitionHash,
    });
    projectAtomicJson(store.catalogFile, <String, Object?>{
      'schema': 1,
      'projects': <Object?>[project.toJson()],
    });
    return project;
  }

  /// What a user's checkout looks like to Git, to prove it was not touched.
  String userState() => <String>[
    git(repository.path, <String>['rev-parse', 'HEAD']),
    git(repository.path, <String>['symbolic-ref', 'HEAD']),
    git(repository.path, <String>['status', '--porcelain']),
    git(repository.path, <String>['worktree', 'list', '--porcelain']),
    git(repository.path, <String>['branch', '--list']),
    File(p.join(repository.path, '.git', 'index')).readAsBytesSync().join(','),
  ].join('\n');

  Map<String, Object?> runFor(String id, BuildProject project) =>
      <String, Object?>{
        'schema': 1,
        'id': id,
        'createdAt': DateTime.now().toUtc().toIso8601String(),
        'status': 'queued',
        'projects': <Object?>[project.toJson()],
        'targets': <String>['app:one'],
        'jobsLimit': 2,
        'memoryMiB': 2048,
        'workers': 2,
        'jobs': <Object?>[
          <String, Object?>{
            'key': 'app:one',
            'project': 'app',
            'target': 'one',
            'status': 'queued',
            'artifacts': <Object?>[],
          },
        ],
      };

  Map<String, Object?> onlyJob(Map<String, Object?> run) =>
      projectObject((run['jobs'] as List<Object?>).single);

  test('lists the working tree, other worktrees and branches', () async {
    BuildProject project = await setUpRepository();
    String release = git(repository.path, <String>['rev-parse', 'release']);
    git(repository.path, <String>[
      'update-ref',
      'refs/remotes/origin/main',
      release,
    ]);
    git(repository.path, <String>[
      'update-ref',
      'refs/remotes/origin/remote-only',
      release,
    ]);
    List<ProjectSource> choices = await projectSourceChoices(project);
    expect(
      choices.map((ProjectSource source) => source.label.split(' ').take(2)),
      <Object?>[
        <String>['working', 'tree'],
        <String>['worktree', p.join(repository.path, '.worktrees', 'feature')],
        <String>['branch', 'feature'],
        <String>['branch', 'main'],
        <String>['branch', 'release'],
        <String>['branch', 'origin/remote-only'],
      ],
    );
    expect(choices.first.name, 'main');
    expect(
      choices.first.commit,
      git(repository.path, <String>['rev-parse', 'HEAD']),
    );
    expect(choices[1].name, 'feature');
    expect(choices.last.remote, isTrue);
    expect(
      choices.map((ProjectSource source) => source.key).toSet(),
      hasLength(6),
    );
  }, skip: Platform.isWindows);

  test('a directory outside Git offers only its working tree', () async {
    BuildProject project = BuildProject.fromJson(<String, Object?>{
      ...declaration(<Map<String, Object?>>[target('one')]),
      'sourceRoot': p.join(fixture.path, 'sources'),
      'relativePath': 'app',
    });
    List<ProjectSource> choices = await projectSourceChoices(project);
    expect(choices.single.isWorkingTree, isTrue);
    expect(choices.single.commit, isNull);
    ProjectSource resolved = await resolveProjectSource(
      project,
      ProjectSource.branch('release'),
    );
    expect(resolved.isWorkingTree, isTrue);
    expect(resolved.warning, contains('not a Git repository'));
  });

  test(
    'a vanished branch or worktree falls back to the working tree',
    () async {
      BuildProject project = await setUpRepository();
      ProjectSource gone = await resolveProjectSource(
        project,
        ProjectSource.branch('deleted'),
      );
      expect(gone.isWorkingTree, isTrue);
      expect(gone.name, 'main');
      expect(
        gone.warning,
        'Branch deleted no longer exists; building the working tree',
      );
      ProjectSource missing = await resolveProjectSource(
        project,
        ProjectSource.worktree(p.join(fixture.path, 'elsewhere')),
      );
      expect(missing.isWorkingTree, isTrue);
      expect(missing.warning, contains('Worktree'));
      await expectLater(
        projectSourceRequest(project, branch: 'deleted'),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        projectSourceRequest(project, worktree: 'nope'),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        projectSourceRequest(project, branch: 'main', workingTree: true),
        throwsA(isA<FormatException>()),
      );
      ProjectSource byBranch = await projectSourceRequest(
        project,
        worktree: 'feature',
      );
      expect(byBranch.path, p.join(repository.path, '.worktrees', 'feature'));
    },
    skip: Platform.isWindows,
  );

  test(
    'selections persist apart from the catalog and the working tree clears them',
    () async {
      BuildProject project = await setUpRepository();
      ProjectSourceState state = ProjectSourceState(store);
      await state.select(
        'app',
        ProjectSource.branch('release', commit: 'a' * 40),
      );
      await store.registerDeclarations(
        <String, String>{'app': project.definitionHash},
        <BuildProject>[project],
      );
      ProjectSource saved = state.selection('app');
      expect(saved.kind, projectSourceBranch);
      expect(saved.name, 'release');
      expect(saved.commit, isNull);
      expect(store.selectedSourceKey('app'), saved.key);
      expect(
        projectReadJson(store.catalogFile).toString(),
        isNot(contains('release')),
      );
      await state.select('app', const ProjectSource.workingTree());
      expect(state.selection('app').isWorkingTree, isTrue);
      expect(store.sourceSelections(), isEmpty);
    },
    skip: Platform.isWindows,
  );

  test(
    'a branch is checked out once per commit without touching the user repository',
    () async {
      BuildProject project = await setUpRepository();
      String before = userState();
      ProjectRepository opened = (await ProjectRepository.open(
        project.directory,
      ))!;
      ProjectSource release = (await opened.branch('release'))!;
      String tree = await checkoutProjectBranch(store, 'app', release, opened);
      expect(File(p.join(tree, 'input.txt')).readAsStringSync(), 'release');
      expect(File(p.join(tree, '.git')).existsSync(), isFalse);
      File unchanged = File(p.join(tree, 'gradlew'));
      final modified = unchanged.lastModifiedSync();
      File marker = File(p.join(tree, 'marker'))..writeAsStringSync('kept');
      expect(await checkoutProjectBranch(store, 'app', release, opened), tree);
      expect(marker.existsSync(), isTrue);

      git(repository.path, <String>['checkout', '-q', 'release']);
      File(p.join(repository.path, 'input.txt')).writeAsStringSync('release 2');
      git(repository.path, <String>['commit', '-q', '-am', 'release 2']);
      git(repository.path, <String>['checkout', '-q', 'main']);
      before = userState();
      ProjectSource moved = (await opened.branch('release'))!;
      expect(moved.commit, isNot(release.commit));
      await checkoutProjectBranch(store, 'app', moved, opened);
      expect(File(p.join(tree, 'input.txt')).readAsStringSync(), 'release 2');
      expect(marker.existsSync(), isFalse);
      expect(unchanged.lastModifiedSync(), modified);
      expect(userState(), before);
    },
    skip: Platform.isWindows,
  );

  test(
    'a branch build uses its own tree, declaration, workspace and kept jars',
    () async {
      BuildProject project = await setUpRepository();
      String before = userState();
      Map<String, Object?> run = runFor(
        'branch',
        project.withSource(ProjectSource.branch('release')),
      );
      expect(await ProjectWorker(store, run).execute(), 0);
      Map<String, Object?> job = onlyJob(run);
      expect(job['status'], 'succeeded', reason: '${job['error']}');
      Map<String, Object?> source = projectObject(job['source']);
      String commit = git(repository.path, <String>['rev-parse', 'release']);
      expect(source['kind'], 'branch');
      expect(source['name'], 'release');
      expect(source['commit'], commit);
      expect(source['shortCommit'], commit.substring(0, 9));
      Map<String, Object?> artifact = projectObject(
        (job['artifacts'] as List<Object?>).single,
      );
      expect(p.basename(artifact['file'] as String), 'release.jar');
      expect(File(artifact['file'] as String).readAsStringSync(), 'release');
      expect(projectObject(artifact['buildSource'])['commit'], commit);
      String key = ProjectSource.branch('release').key;
      expect(
        store.retainedRecord('app', 'one', source: key)!['runId'],
        'branch',
      );
      expect(store.retainedRecord('app', 'one'), isNull);
      expect(
        ProjectWorkspace(store, 'app', 'one', source: key).root.existsSync(),
        isTrue,
      );
      expect(ProjectWorkspace(store, 'app', 'one').root.existsSync(), isFalse);
      expect(
        store.projects().single.targets.single.artifacts.single.path,
        'build/out.jar',
      );
      expect(
        ProjectSourceState(
          store,
        ).declaration('app', key)!.targets.single.artifacts.single.path,
        'build/release.jar',
      );
      expect(userState(), before);
    },
    skip: Platform.isWindows,
  );

  test('a worktree build reads uncommitted files from that worktree', () async {
    BuildProject project = await setUpRepository();
    ProjectSource feature = ProjectSource.worktree(
      p.join(repository.path, '.worktrees', 'feature'),
    );
    Map<String, Object?> run = runFor('worktree', project.withSource(feature));
    expect(await ProjectWorker(store, run).execute(), 0);
    Map<String, Object?> job = onlyJob(run);
    expect(job['status'], 'succeeded', reason: '${job['error']}');
    expect(projectObject(job['source'])['name'], 'feature');
    Map<String, Object?> artifact = projectObject(
      (job['artifacts'] as List<Object?>).single,
    );
    expect(
      File(artifact['file'] as String).readAsStringSync(),
      'feature uncommitted',
    );
    expect(store.retainedRecord('app', 'one', source: feature.key), isNotNull);
  }, skip: Platform.isWindows);

  test(
    'a saved branch that disappeared builds the working tree with a warning',
    () async {
      BuildProject project = await setUpRepository();
      await ProjectSourceState(
        store,
      ).select('app', ProjectSource.branch('release'));
      git(repository.path, <String>['branch', '-q', '-D', 'release']);
      Map<String, Object?> run = runFor('fallback', project);
      expect(await ProjectWorker(store, run).execute(), 0);
      Map<String, Object?> job = onlyJob(run);
      Map<String, Object?> source = projectObject(job['source']);
      expect(source['kind'], 'working-tree');
      expect(source['warning'], contains('release'));
      expect(
        File(
          projectObject((job['artifacts'] as List<Object?>).single)['file']
              as String,
        ).readAsStringSync(),
        'main',
      );
      expect(store.retainedRecord('app', 'one'), isNotNull);
    },
    skip: Platform.isWindows,
  );

  test(
    'the CLI lists, saves and applies sources without changing the saved one for a one-off',
    () async {
      await setUpRepository();
      ProjectBuildService service = ProjectBuildService(
        rootDirectory: store.workspace,
      );
      List<String> output = <String>[];
      List<String> errors = <String>[];
      Future<int> command(List<String> arguments) =>
          service.command(arguments, output: output.add, error: errors.add);
      expect(
        await command(<String>['source', 'app', '--branch', 'release']),
        0,
      );
      expect(await command(<String>['sources', 'app', '--json']), 0);
      Map<String, Object?> listing = projectObject(jsonDecode(output.last));
      expect(projectObject(listing['current'])['name'], 'release');
      List<Map<String, Object?>> sources = (listing['sources'] as List<Object?>)
          .map(projectObject)
          .toList();
      expect(
        sources
            .where((Map<String, Object?> item) => item['selected'] == true)
            .single['name'],
        'release',
      );
      expect(await command(<String>['plan', 'app', '--json']), 0);
      Map<String, Object?> plan = projectObject(jsonDecode(output.last));
      expect(
        projectObject(projectObject(plan['sources'])['app'])['kind'],
        'branch',
      );
      BuildProject planned = (plan['projects'] as List<Object?>)
          .map((Object? item) => BuildProject.fromJson(projectObject(item)))
          .single;
      expect(planned.source!.name, 'release');
      expect(
        await command(<String>['plan', 'app', '--working-tree', '--json']),
        0,
      );
      plan = projectObject(jsonDecode(output.last));
      expect(
        projectObject(projectObject(plan['sources'])['app'])['kind'],
        'working-tree',
      );
      expect(service.sourceSelection('app').name, 'release');
      expect(await command(<String>['list', '--json']), 0);
      Map<String, Object?> listed = projectObject(
        (projectObject(jsonDecode(output.last))['projects'] as List<Object?>)
            .single,
      );
      expect(projectObject(listed['source'])['name'], 'release');
      expect(await command(<String>['plan', '--all', '--branch', 'main']), 2);
      expect(errors.last, contains('need one project'));
      expect(await command(<String>['source', 'app', '--branch', 'gone']), 2);
      expect(await command(<String>['source', 'app']), 2);
      expect(await command(<String>['source', 'app', '--working-tree']), 0);
      expect(service.sourceSelection('app').isWorkingTree, isTrue);
    },
    skip: Platform.isWindows,
  );

  test('source keys are folder safe and stable', () {
    ProjectSource branch = ProjectSource.branch(
      'Release/RC Dec-9'.replaceAll(' ', '-'),
    );
    expect(
      branch.key,
      matches(RegExp(r'^branch-release-rc-dec-9-[0-9a-f]{8}$')),
    );
    expect(ProjectSource.branch('release/rc-dec-9').key, isNot(branch.key));
    expect(projectSourceFolder('app', branch.key), 'app@${branch.key}');
    expect(projectSourceFolderParts('app@${branch.key}'), ('app', branch.key));
    expect(projectSourceFolderParts('app'), ('app', ''));
    expect(() => ProjectSource.branch('-x'), throwsFormatException);
    expect(() => ProjectSource.branch('a..b'), throwsFormatException);
    ProjectSource parsed = ProjectSource.fromJson(branch.toJson());
    expect(parsed.key, branch.key);
    expect(parsed.sameSelection(branch), isTrue);
  });
}
