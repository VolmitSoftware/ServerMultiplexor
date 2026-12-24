import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_build_service.dart';
import 'package:multiplexor/services/projects/project_dashboard.dart';
import 'package:multiplexor/services/projects/project_dashboard_model.dart';
import 'package:multiplexor/services/projects/project_dashboard_prompts.dart';
import 'package:multiplexor/services/projects/project_dashboard_selection.dart';
import 'package:multiplexor/services/projects/project_dashboard_sources.dart';
import 'package:multiplexor/services/projects/project_dashboard_summary.dart';
import 'package:multiplexor/services/projects/project_dashboard_tree.dart';
import 'package:multiplexor/services/projects/project_dashboard_view.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_source.dart';
import 'package:multiplexor/services/projects/project_terminal.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:multiplexor/utils/user_prompt.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory fixture;
  late Directory repository;
  late ProjectBuildService service;
  Map<String, String> environment = <String, String>{...Platform.environment}
    ..remove('GIT_CONFIG_COUNT');

  setUpAll(() => Ui.themeOverride = MonitorTheme.plainAscii());
  tearDownAll(() => Ui.themeOverride = null);

  setUp(() {
    fixture = Directory(
      Directory.systemTemp
          .createTempSync('multiplexor-dashboard-sources-')
          .resolveSymbolicLinksSync(),
    );
    repository = Directory(p.join(fixture.path, 'sources', 'app'))
      ..createSync(recursive: true);
    service = ProjectBuildService(
      rootDirectory: p.join(fixture.path, 'workspace'),
    );
    service.store.directory.createSync(recursive: true);
  });
  tearDown(() => fixture.deleteSync(recursive: true));

  String git(List<String> arguments) {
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
      workingDirectory: repository.path,
      environment: environment,
      includeParentEnvironment: false,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    return '${result.stdout}'.trim();
  }

  /// `main` checked out, a `release` branch, a `feature` worktree under
  /// `.worktrees`, and a remote-only `origin/hotfix`.
  void setUpRepository() {
    File(p.join(repository.path, 'input.txt')).writeAsStringSync('main');
    git(<String>['init', '-q', '-b', 'main']);
    git(<String>['add', '.']);
    git(<String>['commit', '-q', '-m', 'main']);
    git(<String>['branch', 'release']);
    git(<String>[
      'worktree',
      'add',
      '-q',
      '-b',
      'feature',
      p.join(repository.path, '.worktrees', 'feature'),
    ]);
    git(<String>['update-ref', 'refs/remotes/origin/hotfix', 'HEAD']);
    git(<String>['update-ref', 'refs/remotes/origin/main', 'HEAD']);
    projectAtomicJson(service.store.catalogFile, <String, Object?>{
      'schema': 1,
      'projects': <Object?>[
        <String, Object?>{
          'schema': 1,
          'id': 'app',
          'name': 'App',
          'sourceDependencies': <String>[],
          'sourceInputs': <String>[],
          'sourceRoot': p.join(fixture.path, 'sources'),
          'relativePath': 'app',
          'targets': <Object?>[
            <String, Object?>{
              'id': 'one',
              'tasks': <String>['assemble'],
              'arguments': <String>[],
              'java': 25,
              'dependsOn': <String>[],
              'artifacts': <Object?>[],
            },
          ],
        },
      ],
    });
  }

  Future<(int, Map<String, Object?>)> run(List<String> arguments) async {
    List<String> output = <String>[];
    List<String> errors = <String>[];
    int code = await service.command(
      arguments,
      output: output.add,
      error: errors.add,
    );
    expect(code, 0, reason: errors.join('\n'));
    return (code, jsonDecode(output.join('\n')) as Map<String, Object?>);
  }

  test(
    'the picker lists the working tree, worktrees, then local and remote branches',
    () async {
      setUpRepository();
      String head = git(<String>['rev-parse', 'HEAD']).substring(0, 9);
      await service.selectSource('app', branch: 'release');
      List<MenuEntry<int>> entries = projectSourceEntries(
        projectSourceChoicesOf(
          (await run(<String>['sources', 'app', '--json'])).$2,
        ),
      );
      expect(
        <String>[
          for (MenuEntry<int> entry in entries)
            <String>[
              if (entry.isSeparator) '--',
              entry.label,
              ?entry.badge,
              ?entry.detail,
            ].join(' '),
        ],
        <String>[
          'Working tree main $head',
          '-- Worktrees',
          'feature .worktrees/feature $head',
          '-- Branches',
          'feature $head',
          'main $head',
          'release selected $head',
          '-- Remote branches',
          'origin/hotfix $head',
        ],
      );
    },
    skip: Platform.isWindows,
  );

  test('choosing a source saves it through the source command', () async {
    setUpRepository();
    String head = git(<String>['rev-parse', 'HEAD']).substring(0, 9);
    List<ProjectSourceChoice> choices = projectSourceChoicesOf(
      (await run(<String>['sources', 'app', '--json'])).$2,
    );
    List<Map<String, Object?>> catalog = service.catalog();
    Future<String> choose(String name) async {
      List<String> command = projectSourceCommand(
        'app',
        choices
            .firstWhere(
              (ProjectSourceChoice choice) =>
                  choice.source.kind != projectSourceWorkingTree &&
                  choice.source.name == name,
            )
            .source,
      );
      (int, Map<String, Object?>) result = await run(command);
      return projectCommandSummary(
        command,
        code: result.$1,
        output: <String>[jsonEncode(result.$2)],
        errors: const <String>[],
        catalog: catalog,
      );
    }

    expect(await choose('release'), 'App source: branch release $head');
    expect(service.sourceSelection('app').kind, projectSourceBranch);
    expect(service.sourceSelection('app').name, 'release');
    expect(
      await choose('origin/hotfix'),
      'App source: branch origin/hotfix $head',
    );
    expect(service.sourceSelection('app').name, 'origin/hotfix');
    expect(
      projectSourceCommand(
        'app',
        choices
            .firstWhere(
              (ProjectSourceChoice choice) =>
                  choice.source.kind == projectSourceWorktree,
            )
            .source,
      ),
      <String>[
        'source',
        'app',
        '--worktree',
        p.join(repository.path, '.worktrees', 'feature'),
        '--json',
      ],
    );
    List<String> working = projectSourceCommand('app', choices.first.source);
    expect(working, <String>['source', 'app', '--working-tree', '--json']);
    await run(working);
    expect(service.sourceSelection('app').isWorkingTree, isTrue);
  }, skip: Platform.isWindows);

  test('a selection that fell back is marked on its row', () async {
    setUpRepository();
    await service.selectSource('app', branch: 'release');
    git(<String>['branch', '-D', 'release']);
    ProjectSourceTracker tracker = ProjectSourceTracker(
      service.store.sourceSelections,
      service.currentSource,
    );
    expect(tracker.poll(DateTime.now())['app']!.tag, 'branch release');
    await _until(() => tracker.version > 0);
    ProjectDashboardSource source = tracker.poll(DateTime.now())['app']!;
    expect(source.tag, 'branch release missing');
    expect(
      source.warning,
      'Branch release no longer exists; building the working tree',
    );
    List<String> frame = _frame(
      service.catalog(),
      <String, ProjectDashboardSource>{'app': source},
    );
    expect(
      frame.where(
        (String line) => line.contains('App / one  branch release missing'),
      ),
      hasLength(1),
    );
    Map<String, Object?> listing = (await run(<String>[
      'sources',
      'app',
      '--json',
    ])).$2;
    expect(
      projectSourceEntries(projectSourceChoicesOf(listing)).first.badge,
      'selected',
    );
  }, skip: Platform.isWindows);

  test(
    'rows name a branch or worktree source and nothing for the working tree',
    () {
      List<Map<String, Object?>> catalog = <Map<String, Object?>>[
        <String, Object?>{
          'id': 'adapt',
          'name': 'Adapt',
          'targets': <Object?>[
            <String, Object?>{'id': 'bukkit'},
            <String, Object?>{'id': 'fabric'},
          ],
        },
        <String, Object?>{
          'id': 'iris',
          'name': 'Iris',
          'targets': <Object?>[
            <String, Object?>{'id': 'bukkit'},
          ],
        },
        <String, Object?>{
          'id': 'react',
          'name': 'React',
          'targets': <Object?>[
            <String, Object?>{'id': 'bukkit'},
          ],
        },
      ];
      List<String> frame = _frame(catalog, <String, ProjectDashboardSource>{
        'adapt': ProjectDashboardSource(ProjectSource.branch('dev')),
        'iris': ProjectDashboardSource(
          ProjectSource.worktree('/src/Iris/.worktrees/hydro'),
        ),
      });
      String line(String text) =>
          frame.firstWhere((String line) => line.contains(text)).trimRight();
      expect(line('Adapt (2)'), contains('Adapt (2)  branch dev '));
      expect(line('Iris / bukkit'), contains('Iris / bukkit  worktree hydro'));
      expect(line('React / bukkit'), isNot(contains('branch')));
      expect(line('React / bukkit'), isNot(contains('worktree')));
      expect(frame.last, contains('Ctrl+K Commands'));
    },
  );

  test('runs and jobs name the source they were built from', () {
    String commit = 'a' * 40;
    Map<String, Object?> branch = ProjectSource.branch(
      'dev',
      commit: commit,
    ).toJson();
    Map<String, Object?> run = <String, Object?>{
      'id': 'run-1',
      'status': 'succeeded',
      'projects': <Object?>[
        <String, Object?>{'id': 'adapt', 'name': 'Adapt'},
        <String, Object?>{'id': 'iris', 'name': 'Iris'},
      ],
      'sources': <String, Object?>{
        'adapt': branch,
        'iris': const ProjectSource.workingTree(name: 'main').toJson(),
      },
      'jobs': <Object?>[
        <String, Object?>{
          'key': 'adapt:bukkit',
          'project': 'adapt',
          'target': 'bukkit',
          'status': 'succeeded',
          'source': branch,
        },
        <String, Object?>{
          'key': 'iris:bukkit',
          'project': 'iris',
          'target': 'bukkit',
          'status': 'succeeded',
        },
      ],
    };
    expect(projectRunSources(run), 'Adapt branch dev aaaaaaaaa');
    List<ProjectDashboardRow> rows = projectDashboardRows(
      <Map<String, Object?>>[
        <String, Object?>{
          'id': 'adapt',
          'targets': <Object?>[
            <String, Object?>{'id': 'bukkit'},
          ],
        },
        <String, Object?>{
          'id': 'iris',
          'targets': <Object?>[
            <String, Object?>{'id': 'bukkit'},
          ],
        },
      ],
      run,
    );
    expect(
      rows.first.detail,
      'not delivered: no destination takes it / branch dev aaaaaaaaa',
    );
    expect(rows.last.detail, 'not delivered: no destination takes it');
    expect(
      projectSourceText(
        ProjectSource.worktree(
          '/src/Iris/.worktrees/hydro',
          commit: commit,
        ).toJson(),
      ),
      'worktree hydro aaaaaaaaa',
    );
    expect(
      projectSourceText(
        const ProjectSource.workingTree(warning: 'gone').toJson(),
      ),
      'working tree (fallback)',
    );
    List<String> frame({required bool pinned}) => renderProjectDashboard(
      columns: 140,
      lines: 30,
      nodes: projectDashboardTree(rows, <String>{}),
      checked: <String>{},
      limits: ProjectBuildLimits.defaults(),
      selected: 0,
      run: run,
      pinnedRun: pinned,
      logs: const <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: DateTime.utc(2026),
    ).lines;
    final current = frame(pinned: false);
    expect(current[3], contains('PROJECTS / 2 TARGETS'));
    expect(current.join('\n'), contains('branch dev aaaaaaaaa'));
    final history = frame(pinned: true);
    expect(history[3], contains('HISTORY'));
    expect(history[3], contains('/ Adapt branch dev aaaaaaaaa'));
  });

  test('g opens the source prompt for the selected project', () async {
    _Terminal terminal = _Terminal();
    List<(ProjectDashboardAction, String?)> prompts =
        <(ProjectDashboardAction, String?)>[];
    List<List<String>> commands = <List<String>>[];
    Future<void> running = ProjectDashboard.withCallbacks(
      loadCatalog: () => <Map<String, Object?>>[
        <String, Object?>{
          'id': 'adapt',
          'name': 'Adapt',
          'targets': <Object?>[
            <String, Object?>{'id': 'bukkit'},
          ],
        },
      ],
      loadStatus: () => <String, Object?>{'runs': <Object?>[]},
      loadSources: () => <String, ProjectSource>{
        'adapt': ProjectSource.branch('dev'),
      },
      resolveSource: (String project) async =>
          ProjectSource.branch('dev', commit: 'b' * 40),
      command:
          (
            List<String> arguments, {
            required void Function(String) output,
            required void Function(String) error,
          }) async {
            commands.add(arguments);
            return 0;
          },
      prompt:
          (
            ProjectDashboardAction action,
            ProjectDashboardSelection selection,
          ) async {
            prompts.add((action, selection.project));
            return projectSourceCommand(
              selection.project!,
              ProjectSource.branch('dev'),
            );
          },
      terminal: terminal,
      theme: MonitorTheme.plainAscii(),
      refreshInterval: const Duration(milliseconds: 2),
      yieldInterval: const Duration(milliseconds: 1),
    ).run();
    await _until(() => terminal.output.contains('Adapt / bukkit  branch dev'));
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'g'));
    await _until(() => commands.isNotEmpty);
    terminal.input.add(const TermEvent(TermEventKind.char, char: 'q'));
    await running;
    expect(prompts, <(ProjectDashboardAction, String?)>[
      (ProjectDashboardAction.source, 'adapt'),
    ]);
    expect(commands.single, <String>[
      'source',
      'adapt',
      '--branch',
      'dev',
      '--json',
    ]);
    expect(terminal.output, contains('source: branch dev bbbbbbbbb'));
  });
}

List<String> _frame(
  List<Map<String, Object?>> catalog,
  Map<String, ProjectDashboardSource> sources,
) => renderProjectDashboard(
  columns: 140,
  lines: 30,
  nodes: projectDashboardTree(projectDashboardRows(catalog, null), <String>{}),
  checked: <String>{},
  limits: ProjectBuildLimits.defaults(),
  selected: 0,
  run: null,
  sources: sources,
  logs: const <String>[],
  notice: '',
  stale: false,
  theme: MonitorTheme.plainAscii(),
  now: DateTime.utc(2026),
).lines;

class _Terminal implements ProjectTerminal {
  final Queue<TermEvent> input = Queue<TermEvent>();
  final StringBuffer _output = StringBuffer();
  String get output => _output.toString();

  @override
  bool get hasTerminal => true;
  @override
  int columns = 120;
  @override
  int lines = 24;
  @override
  void activate() {}
  @override
  TermEvent? readEventTimeout(Duration timeout) =>
      input.isEmpty ? null : input.removeFirst();
  @override
  void write(String text) => _output.write(text);
  @override
  void restore() {}
}

Future<void> _until(bool Function() condition) async {
  DateTime end = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(end)) fail('Condition not reached');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}
