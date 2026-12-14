import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_dashboard_model.dart';
import 'package:multiplexor/services/projects/project_dashboard_tree.dart';
import 'package:multiplexor/services/projects/project_dashboard_view.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

Map<String, Object?> _job(
  String target,
  String status, {
  Map<String, Object?> extra = const <String, Object?>{},
}) => <String, Object?>{
  'key': 'iris:$target',
  'project': 'iris',
  'target': target,
  'status': status,
  ...extra,
};

Map<String, Object?> _delivered(String destination) => <String, Object?>{
  'deliveryStatus': 'succeeded',
  'deliveries': <Object?>[
    <String, Object?>{
      'status': 'succeeded',
      'destination': destination,
      'actions': <Object?>[
        <String, Object?>{'action': 'replace', 'file': 'iris.jar'},
      ],
    },
    <String, Object?>{
      'status': 'skipped',
      'destination': 'mods',
      'actions': <Object?>[],
    },
  ],
};

const Map<String, Object?> _ran = <String, Object?>{
  'startedAt': '2026-01-01T00:00:00Z',
  'finishedAt': '2026-01-01T00:02:00Z',
};

void main() {
  List<Map<String, Object?>> catalog = <Map<String, Object?>>[
    <String, Object?>{
      'id': 'iris',
      'name': 'Iris',
      'targets': <Object?>[
        for (String target in <String>['bukkit', 'fabric', 'forge', 'api'])
          <String, Object?>{'id': target},
      ],
    },
  ];
  Map<String, Object?> yesterday = <String, Object?>{
    'id': 'run-old',
    'status': 'succeeded',
    'jobs': <Object?>[
      for (String target in <String>['bukkit', 'fabric', 'forge', 'api'])
        _job(target, 'succeeded', extra: _ran),
    ],
  };
  Map<String, Object?> building = <String, Object?>{
    'id': 'run-now',
    'status': 'running',
    'projects': <Object?>[
      <String, Object?>{
        'id': 'iris',
        'name': 'Iris',
        'targets': <Object?>[
          <String, Object?>{'id': 'bukkit'},
          <String, Object?>{'id': 'api'},
          <String, Object?>{
            'id': 'fabric',
            'dependsOn': <String>['iris:api'],
          },
        ],
      },
    ],
    'jobs': <Object?>[
      _job(
        'bukkit',
        'succeeded',
        extra: <String, Object?>{
          ..._ran,
          'reusedFrom': 'run-old',
          ..._delivered('plugins'),
        },
      ),
      _job(
        'api',
        'running',
        extra: <String, Object?>{
          'startedAt': '2026-01-03T00:00:00Z',
          'currentTask': ':api:compileJava',
        },
      ),
      _job('fabric', 'queued'),
    ],
  };
  DateTime now = DateTime.utc(2026, 1, 3, 0, 0, 40);

  test('a queued target reads queued, not its older result', () {
    Map<String, ProjectDashboardRow> rows = <String, ProjectDashboardRow>{
      for (ProjectDashboardRow row in projectDashboardRows(
        catalog,
        building,
        earlier: <Map<String, Object?>>[yesterday],
      ))
        row.target: row,
    };
    expect(rows['fabric']!.displayStatus, 'queued');
    expect(rows['fabric']!.runId, 'run-now');
    expect(rows['fabric']!.detail, 'after iris:api');
    expect(rows['fabric']!.time(now), '-');
    expect(rows['api']!.displayStatus, 'running');
    expect(rows['api']!.detail, ':api:compileJava');
    expect(rows['api']!.time(now), '40s');
    expect(rows['bukkit']!.displayStatus, 'reused');
    expect(rows['bukkit']!.detail, 'delivered to plugins');
    expect(rows['bukkit']!.current, isTrue);
    // Not part of this build: yesterday's result, dated.
    expect(rows['forge']!.displayStatus, 'built');
    expect(rows['forge']!.current, isFalse);
    expect(rows['forge']!.time(now), '1d ago');
  });

  test(
    'an independently queued run stays visible alongside an active build',
    () {
      Map<String, Object?> next = <String, Object?>{
        'id': 'run-next',
        'status': 'queued',
        'jobs': <Object?>[_job('forge', 'queued'), _job('fabric', 'queued')],
      };
      Map<String, ProjectDashboardRow> rows = <String, ProjectDashboardRow>{
        for (ProjectDashboardRow row in projectDashboardRows(
          catalog,
          next,
          earlier: <Map<String, Object?>>[building, yesterday],
        ))
          row.target: row,
      };
      expect(rows['forge']!.displayStatus, 'queued');
      expect(rows['forge']!.detail, 'waiting for a free slot');
      expect(rows['forge']!.current, isTrue);
      // Queued twice: the running build reaches it first.
      expect(rows['fabric']!.runId, 'run-now');
    },
  );

  test('jobs a dead run left open read interrupted', () {
    ProjectDashboardRow row = projectDashboardRows(catalog, <String, Object?>{
      ...building,
      'status': 'interrupted',
    }).firstWhere((ProjectDashboardRow row) => row.target == 'api');
    expect(row.displayStatus, 'interrupted');
    expect(row.time(now), '-');
  });

  test('no good build reads succeeded, on rows, branches or runs', () {
    Map<String, Object?> finished = <String, Object?>{
      'id': 'run-done',
      'status': 'succeeded',
      'createdAt': '2026-01-03T00:00:00Z',
      'jobs': <Object?>[
        _job(
          'bukkit',
          'succeeded',
          extra: <String, Object?>{..._ran, ..._delivered('plugins')},
        ),
        _job(
          'fabric',
          'succeeded',
          extra: <String, Object?>{
            ..._ran,
            'reusedFrom': 'run-old',
            ..._delivered('everything'),
          },
        ),
        _job(
          'api',
          'succeeded',
          extra: <String, Object?>{..._ran, 'reusedFrom': 'run-old'},
        ),
      ],
    };
    List<ProjectDashboardRow> rows = projectDashboardRows(catalog, finished);
    ProjectDashboardNode project = projectDashboardTree(rows, <String>{
      'iris:',
    }).single;
    expect(project.status, 'partial');
    List<ProjectDashboardRow> built = rows
        .where((ProjectDashboardRow row) => row.job.isNotEmpty)
        .toList();
    ProjectDashboardNode ran = ProjectDashboardNode(
      project: 'iris',
      name: 'Iris',
      targets: built,
    );
    expect(ran.status, 'built 1/3');
    expect(ran.detail, '1 built, 2 reused');
    expect(
      ProjectDashboardNode(
        project: 'iris',
        name: 'Iris',
        targets: built.skip(1).toList(),
      ).status,
      'reused',
    );
    expect(projectRunStatus(finished), 'finished');
    expect(
      projectRunOutcome(finished),
      '1 built, 2 reused; 2 delivered, 1 not delivered',
    );
    List<String> frame = renderProjectDashboard(
      columns: 160,
      lines: 30,
      nodes: projectDashboardTree(rows, <String>{}),
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 1, memoryMiB: 2048, workers: 2),
      selected: 0,
      run: finished,
      runs: <Map<String, Object?>>[finished],
      logs: <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: now,
    ).lines;
    expect(frame.join('\n').toLowerCase(), isNot(contains('succeeded')));
    expect(
      frame.firstWhere((String line) => line.contains('fabric')),
      allOf(contains('reused'), contains('delivered to everything')),
    );
    expect(
      frame.firstWhere((String line) => line.contains('] api')),
      contains('not delivered: no destination takes it'),
    );
  });

  test('a build in progress names its Gradle tasks at every width', () {
    Map<String, Object?> next = <String, Object?>{
      'id': 'run-next',
      'status': 'queued',
      'jobs': <Object?>[_job('forge', 'queued')],
    };
    List<Map<String, Object?>> runs = <Map<String, Object?>>[
      next,
      building,
      yesterday,
    ];
    for (int columns in <int>[80, 130, 200]) {
      for (MonitorTheme theme in <MonitorTheme>[
        MonitorTheme.plainAscii(),
        MonitorTheme.plain(),
      ]) {
        ProjectDashboardFrame frame = renderProjectDashboard(
          columns: columns,
          lines: 30,
          // Collapsed, as a large workspace opens.
          nodes: projectDashboardTree(
            projectDashboardRows(catalog, next, earlier: runs.skip(1)),
            <String>{'iris:'},
          ),
          checked: <String>{},
          limits: ProjectBuildLimits(jobs: 1, memoryMiB: 2048, workers: 2),
          selected: 0,
          run: building,
          runs: runs,
          logs: <String>[],
          notice: '',
          stale: false,
          theme: theme,
          now: now,
        );
        expect(
          frame.lines[1],
          startsWith('RUNNING  1/3: 1 running, 1 queued, 1 reused / Iris'),
        );
        expect(
          frame.lines[2],
          allOf(
            contains(' 1/3 '),
            contains('queued: iris:fabric'),
            contains('1 run waiting (1 target)'),
          ),
        );
        expect(
          frame.lines[3],
          allOf(
            startsWith('running'),
            contains('Iris api'),
            contains(':api:compileJava'),
            endsWith('40s'),
          ),
        );
        expect(frame.lines[4], startsWith('p Limits: 1 job '));
        // The tree starts below the activity lines, and clicks follow it.
        int row = frame.targetRows.keys.single;
        expect(frame.lines[row], contains('Iris (4)'));
        expect(frame.lines[row], contains('running'));
        expect(frame.selectAllRow, row - 1);
        expect(frame.checkboxes[row]!.id, 'iris:');
      }
    }
  });

  test('a short terminal keeps the tree and drops the activity lines', () {
    ProjectDashboardFrame frame = renderProjectDashboard(
      columns: 80,
      lines: 14,
      nodes: projectDashboardTree(
        projectDashboardRows(catalog, building),
        <String>{},
      ),
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 1, memoryMiB: 2048, workers: 2),
      selected: 0,
      run: building,
      runs: <Map<String, Object?>>[building],
      logs: <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: now,
    );
    expect(frame.lines[2], startsWith('p Limits'));
    expect(frame.targetRows, isNotEmpty);
  });

  test('scheduler snapshot shows live workers and admission reasons', () {
    for (final size in [(100, 16), (48, 8)]) {
      final frame = renderProjectDashboard(
        columns: size.$1,
        lines: size.$2,
        nodes: [],
        checked: {},
        limits: ProjectBuildLimits.defaults(),
        selected: 0,
        run: building,
        logs: [],
        notice: '',
        stale: false,
        theme: MonitorTheme.plain(),
        now: now,
        allocation: {
          'running': 5,
          'workersUsed': 15,
          'workers': 16,
          'ready': 3,
          'waiting': {'memory pressure': 3},
        },
      );
      final text = frame.lines.join(' ').replaceAll(RegExp(r' +'), ' ');
      expect(text, contains('5 targets running · 15/16 workers · 3 ready'));
      expect(text, contains('3 memory pressure'));
    }
  });

  test('a pending throttle leaves the running allocation visible', () {
    final frame = renderProjectDashboard(
      columns: 120,
      lines: 24,
      nodes: [],
      checked: {},
      selected: 0,
      limits: ProjectBuildLimits.defaults(),
      run: building,
      logs: [],
      notice: '',
      stale: false,
      theme: MonitorTheme.plain(),
      now: now,
      allocation: {
        'running': 1,
        'workersUsed': 2,
        'workers': 2,
        'ready': 3,
        'nextWorkers': 1,
        'taskSlots': 1,
        'reason': 'quiet',
        'waitingTasks': [':test'],
      },
    );
    final text = frame.lines.join(' ');
    expect(text, contains('quiet · Waiting :test · next 1 · 1 task slot'));
    expect(text, contains('2/2 workers'));
  });

  test('the reuse switch is always on screen', () {
    String limits(bool reuse) => renderProjectDashboard(
      columns: 100,
      lines: 24,
      nodes: <ProjectDashboardNode>[],
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 1, memoryMiB: 2048, workers: 2),
      selected: 0,
      run: null,
      reuse: reuse,
      logs: <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: now,
    ).lines.join('\n');
    expect(limits(false), contains('u Reuse: off'));
    expect(
      limits(true),
      contains('u Reuse: ON, unchanged targets skip Gradle'),
    );
  });
}
