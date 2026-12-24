import 'dart:convert';

import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_dashboard_model.dart';
import 'package:multiplexor/services/projects/project_dashboard_summary.dart';
import 'package:multiplexor/services/projects/project_dashboard_tree.dart';
import 'package:multiplexor/services/projects/project_dashboard_view.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/button.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

ProjectDashboardFrame _renderTree(
  List<ProjectDashboardNode> nodes, {
  int columns = 80,
  int lines = 24,
  int selected = 0,
  Set<String> checked = const <String>{},
  MonitorTheme? theme,
  bool showOutput = false,
  int logOffset = 0,
  List<String> logs = const <String>['compiler output marker'],
}) => renderProjectDashboard(
  columns: columns,
  lines: lines,
  nodes: nodes,
  checked: checked,
  limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
  selected: selected,
  run: null,
  logs: logs,
  notice: '',
  stale: false,
  theme: theme ?? MonitorTheme.plainAscii(),
  now: DateTime.utc(2026),
  showOutput: showOutput,
  logOffset: logOffset,
);

/// The rows of the controls, found by More.
Map<int, List<ButtonSpan>> _toolbar(
  ProjectDashboardFrame frame,
) => <int, List<ButtonSpan>>{
  for (final MapEntry<int, List<ButtonSpan>> row in frame.buttons.entries)
    if (row.value.any((ButtonSpan span) => span.id == 'm')) row.key: row.value,
};

void main() {
  List<Map<String, Object?>> catalog = <Map<String, Object?>>[
    <String, Object?>{
      'id': 'iris',
      'name': 'Iris',
      'targets': <Object?>[
        <String, Object?>{'id': 'bukkit'},
        <String, Object?>{'id': 'fabric-26.1'},
      ],
    },
  ];
  Map<String, Object?> run = <String, Object?>{
    'id': 'run-1',
    'status': 'running',
    'jobsLimit': 2,
    'memoryMiB': 8192,
    'workers': 2,
    'jobs': <Object?>[
      <String, Object?>{
        'key': 'iris:fabric-26.1',
        'project': 'iris',
        'target': 'fabric-26.1',
        'status': 'running',
        'currentTask': ':compileJava',
        'startedAt': '2026-01-01T00:00:00Z',
      },
    ],
  };
  List<Map<String, Object?>> groupedCatalog = <Map<String, Object?>>[
    <String, Object?>{
      'id': 'iris',
      'name': 'Iris',
      'targets': <Object?>[
        for (String target in <String>[
          'bukkit',
          'fabric-26.1',
          'fabric-26.2',
          'forge-26.1',
          'forge-26.2',
          'neoforge-26.1',
          'neoforge-26.2',
        ])
          <String, Object?>{'id': target},
      ],
    },
    <String, Object?>{
      'id': 'gloss',
      'name': 'Gloss',
      'targets': <Object?>[
        <String, Object?>{'id': 'bukkit'},
      ],
    },
  ];

  test('catalog keeps every target mounted while selected jobs run', () {
    List<ProjectDashboardRow> rows = projectDashboardRows(catalog, run);
    expect(rows.map((ProjectDashboardRow row) => row.key), <String>[
      'iris:bukkit',
      'iris:fabric-26.1',
    ]);
    expect(rows.first.status, 'ready');
    expect(rows.last.status, 'running');
    expect(rows.last.task, ':compileJava');
    expect(rows.last.elapsed(DateTime.utc(2026, 1, 1, 0, 1, 5)), '1m 5s');
  });

  test('run timer measures wall time including queue and preparation', () {
    for (String status in <String>['queued', 'preparing', 'running']) {
      Map<String, Object?> active = <String, Object?>{
        'status': status,
        'createdAt': '2026-01-01T00:00:00Z',
        'startedAt': '2026-01-01T00:00:10Z',
        'jobs': <Object?>[
          for (int index = 0; index < 4; index++)
            <String, Object?>{'startedAt': '2026-01-01T00:00:20Z'},
        ],
      };
      expect(
        projectRunTiming(active, DateTime.utc(2026, 1, 1, 0, 2, 3)),
        'Elapsed 2m 3s',
      );
      expect(
        projectRunTiming(active, DateTime.utc(2026, 1, 1, 0, 2, 4)),
        'Elapsed 2m 4s',
      );
    }
  });

  test('delivery progress and warnings remain visible after compilation', () {
    Map<String, Object?> job = <String, Object?>{
      'status': 'succeeded',
      'deliveryStatus': 'running',
      'currentTask': 'Delivering to exports',
    };
    ProjectDashboardRow row = ProjectDashboardRow(
      project: 'example',
      target: 'bukkit',
      name: 'Example',
      job: job,
      registered: true,
    );
    expect(row.status, 'delivering');
    expect(row.task, 'Delivering to exports');
    job['deliveryStatus'] = 'failed';
    job['deliveryWarning'] = 'Delivery to exports failed';
    expect(row.status, 'succeeded');
    expect(row.displayStatus, 'undelivered');
    expect(row.warning, 'Delivery to exports failed');
    expect(row.error, isEmpty);
  });

  test('a target served from retained artifacts reads reused', () {
    Map<String, Object?> job = <String, Object?>{
      'status': 'succeeded',
      'reusedFrom': 'run-1',
    };
    ProjectDashboardRow row = ProjectDashboardRow(
      project: 'example',
      target: 'bukkit',
      name: 'Example',
      job: job,
      registered: true,
    );
    expect(row.status, 'succeeded');
    expect(row.displayStatus, 'reused');
    job['deliveryWarning'] = 'Delivery to exports failed';
    expect(row.displayStatus, 'undelivered');
    job.remove('deliveryWarning');
    job.remove('reusedFrom');
    expect(row.displayStatus, 'built');
  });

  test('jars built without tests say so', () {
    ProjectDashboardRow row(bool untested) => ProjectDashboardRow(
      project: 'example',
      target: 'bukkit',
      name: 'Example',
      job: <String, Object?>{
        'status': 'succeeded',
        if (untested) 'untested': true,
      },
      registered: true,
    );
    expect(row(true).displayStatus, 'built');
    expect(row(true).detail, startsWith('untested'));
    expect(row(false).detail, isNot(contains('untested')));
  });

  test('finished and interrupted run timers stop advancing', () {
    for (String status in <String>['succeeded', 'failed', 'cancelled']) {
      Map<String, Object?> completed = <String, Object?>{
        'status': status,
        'createdAt': '2026-01-01T00:00:00Z',
        'finishedAt': '2026-01-01T00:05:21Z',
      };
      expect(
        projectRunTiming(completed, DateTime.utc(2026, 1, 2)),
        'Total 5m 21s',
      );
    }
    expect(
      projectRunTiming(<String, Object?>{
        'status': 'interrupted',
        'createdAt': '2026-01-01T00:00:00Z',
        'heartbeatAt': '2026-01-01T00:01:45Z',
      }, DateTime.utc(2026, 1, 2)),
      'Total 1m 45s',
    );
    expect(
      projectRunTiming(<String, Object?>{
        'status': 'running',
        'startedAt': '2026-01-01T00:01:00Z',
      }, DateTime.utc(2026, 1, 1)),
      'Elapsed 0s',
    );
    expect(
      projectRunTiming(<String, Object?>{
        'status': 'failed',
        'createdAt': 'invalid',
      }, DateTime.utc(2026)),
      'Total -',
    );
  });

  test('active run timer gives the space back to the list when idle', () {
    for (int columns in <int>[48, 80, 120]) {
      for (bool completed in <bool>[false, true]) {
        ProjectDashboardFrame frame = renderProjectDashboard(
          columns: columns,
          lines: 24,
          nodes: <ProjectDashboardNode>[],
          checked: <String>{},
          limits: ProjectBuildLimits.defaults(),
          selected: 0,
          run: <String, Object?>{
            'id': 'run-${'1234567890' * 8}',
            'status': completed ? 'succeeded' : 'running',
            'createdAt': '2026-01-01T00:00:00Z',
            if (completed) 'finishedAt': '2026-01-01T00:10:03Z',
          },
          logs: <String>[],
          notice: '',
          stale: false,
          theme: MonitorTheme.plainAscii(),
          now: DateTime.utc(2026, 1, 1, 0, 10, 3),
        );
        String header = Ansi.strip(frame.lines[1]);
        if (completed) {
          expect(header, contains('PROJECTS /'));
          expect(header, isNot(contains('FINISHED')));
        } else {
          expect(header.trimLeft(), startsWith('RUNNING'));
          expect(header.trimRight(), endsWith('Elapsed 10m 3s'));
        }
        expect(header.length, columns);
      }
    }
  });

  test(
    'build choices omit only projects with exclusively library artifacts',
    () {
      Map<String, Object?> target(String id, List<String?> roles) =>
          <String, Object?>{
            'id': id,
            'artifacts': <Object?>[
              for (String? role in roles) <String, Object?>{'role': ?role},
            ],
          };
      List<Map<String, Object?>> projects = <Map<String, Object?>>[
        <String, Object?>{
          'id': 'library',
          'targets': <Object?>[
            target('shared', <String?>['library']),
            target('native', <String?>['library']),
          ],
        },
        <String, Object?>{
          'id': 'mixed',
          'targets': <Object?>[
            target('api', <String?>['library']),
            target('bukkit', <String?>['runtime']),
          ],
        },
        <String, Object?>{
          'id': 'api',
          'targets': <Object?>[
            target('api', <String?>['api']),
          ],
        },
        <String, Object?>{
          'id': 'implicit-runtime',
          'targets': <Object?>[
            target('bukkit', <String?>[null]),
          ],
        },
        <String, Object?>{
          'id': 'utility',
          'targets': <Object?>[target('check', <String?>[])],
        },
        <String, Object?>{'id': 'empty', 'targets': <Object?>[]},
      ];
      expect(
        projectDashboardCatalog(
          projects,
        ).map((Map<String, Object?> p) => p['id']),
        <String>['mixed', 'api', 'implicit-runtime', 'utility', 'empty'],
      );
      expect(
        projectDashboardRows(
          projects,
          null,
        ).map((ProjectDashboardRow row) => row.key),
        <String>[
          'mixed:api',
          'mixed:bukkit',
          'api:api',
          'implicit-runtime:bukkit',
          'utility:check',
        ],
      );
    },
  );

  test('library build history remains named and cannot be selected', () {
    List<ProjectDashboardRow> rows = projectDashboardRows(
      <Map<String, Object?>>[
        <String, Object?>{
          'id': 'shared',
          'name': 'Shared Library',
          'targets': <Object?>[
            <String, Object?>{
              'id': 'library',
              'artifacts': <Object?>[
                <String, Object?>{'role': 'library'},
              ],
            },
          ],
        },
      ],
      <String, Object?>{
        'jobs': <Object?>[
          <String, Object?>{
            'key': 'shared:library',
            'project': 'shared',
            'target': 'library',
            'status': 'blocked',
            'error': 'Definition changed; scan sources.',
          },
        ],
      },
    );
    expect(rows.single.name, 'Shared Library');
    expect(rows.single.registered, isFalse);
    expect(rows.single.error, 'Definition changed; scan sources.');
    expect(projectDashboardTree(rows, <String>{}).single.buildKeys, isEmpty);
  });

  test('run targets remain inspectable after catalog removal', () {
    List<ProjectDashboardRow> rows = projectDashboardRows(
      <Map<String, Object?>>[],
      run,
    );
    expect(rows.single.key, 'iris:fabric-26.1');
    expect(rows.single.status, 'running');
  });

  test('project groups retain children when collapsed', () {
    List<ProjectDashboardRow> rows = projectDashboardRows(catalog, run);
    List<ProjectDashboardNode> expanded = projectDashboardTree(
      rows,
      <String>{},
    );
    expect(expanded.map((ProjectDashboardNode node) => node.key), <String>[
      'iris:',
      'iris:bukkit',
      'iris:fabric-26.1',
    ]);
    expect(expanded.first.isProject, isTrue);
    expect(expanded.first.expanded, isTrue);
    expect(expanded.first.buildKeys, <String>[
      'iris:bukkit',
      'iris:fabric-26.1',
    ]);
    expect(expanded[1].lastChild, isFalse);
    expect(expanded.last.lastChild, isTrue);

    ProjectDashboardNode collapsed = projectDashboardTree(rows, <String>{
      'iris:',
    }).single;
    expect(collapsed.expanded, isFalse);
    expect(collapsed.buildKeys, expanded.first.buildKeys);
  });

  test('repeated loaders form nested branches with stable target keys', () {
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(groupedCatalog, null),
      <String>{},
    );
    expect(nodes.map((ProjectDashboardNode node) => node.key), <String>[
      'iris:',
      'iris:bukkit',
      'iris:@fabric',
      'iris:fabric-26.1',
      'iris:fabric-26.2',
      'iris:@forge',
      'iris:forge-26.1',
      'iris:forge-26.2',
      'iris:@neoforge',
      'iris:neoforge-26.1',
      'iris:neoforge-26.2',
      'gloss:bukkit',
    ]);
    expect(nodes.first.isProject, isTrue);
    expect(nodes.first.isBranch, isTrue);
    expect(nodes.first.depth, 0);
    expect(nodes.first.ancestors, isEmpty);
    for (String loader in <String>['fabric', 'forge', 'neoforge']) {
      ProjectDashboardNode branch = nodes.singleWhere(
        (ProjectDashboardNode node) => node.key == 'iris:@$loader',
      );
      expect(branch.isBranch, isTrue);
      expect(branch.isProject, isFalse);
      expect(branch.parentKey, 'iris:');
      expect(branch.depth, 1);
      expect(branch.ancestors, <String>['iris:']);
      expect(branch.displayLabel, switch (loader) {
        'fabric' => 'Fabric',
        'forge' => 'Forge',
        _ => 'NeoForge',
      });
      expect(branch.buildKeys, <String>[
        'iris:$loader-26.1',
        'iris:$loader-26.2',
      ]);
      ProjectDashboardNode leaf = nodes.singleWhere(
        (ProjectDashboardNode node) => node.key == 'iris:$loader-26.2',
      );
      expect(leaf.isBranch, isFalse);
      expect(leaf.isProject, isFalse);
      expect(leaf.depth, 2);
      expect(leaf.parentKey, branch.key);
      expect(leaf.ancestors, <String>['iris:', branch.key]);
      expect(leaf.ancestorLastChildren, <bool>[loader == 'neoforge']);
      expect(leaf.displayLabel, '26.2');
      expect(leaf.lastChild, isTrue);
    }
  });

  test('singleton projects and loader targets have no redundant branch', () {
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(<Map<String, Object?>>[
        ...catalog,
        groupedCatalog.last,
      ], null),
      <String>{'gloss:'},
    );
    expect(nodes.map((ProjectDashboardNode node) => node.key), <String>[
      'iris:',
      'iris:bukkit',
      'iris:fabric-26.1',
      'gloss:bukkit',
    ]);
    ProjectDashboardNode single = nodes.last;
    expect(single.depth, 0);
    expect(single.isProject, isFalse);
    expect(single.isBranch, isFalse);
    expect(single.parentKey, isNull);
    expect(single.ancestors, isEmpty);
    expect(single.displayLabel, 'Gloss / bukkit');
    expect(single.buildKeys, <String>['gloss:bukkit']);
    expect(nodes[2].displayLabel, 'fabric-26.1');
    expect(nodes[2].depth, 1);

    ProjectDashboardFrame frame = _renderTree(nodes);
    expect(frame.disclosures.values.map((ButtonSpan span) => span.id), <String>[
      'iris:',
    ]);
    expect(
      frame.checkboxes.values.map((ButtonSpan span) => span.id),
      contains('gloss:bukkit'),
    );
    expect(frame.lines.join('\n'), contains('3 TARGETS'));
  });

  test('loader checkbox states aggregate only registered descendants', () {
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(groupedCatalog, <String, Object?>{
        'jobs': <Object?>[
          <String, Object?>{
            'project': 'iris',
            'target': 'forge-previous',
            'status': 'failed',
          },
        ],
      }),
      <String>{},
    );
    ProjectDashboardNode forge = nodes.singleWhere(
      (ProjectDashboardNode node) => node.key == 'iris:@forge',
    );
    expect(forge.targets.length, 3);
    expect(forge.status, 'failed');
    expect(forge.checkbox(<String>{}), '[ ]');
    expect(forge.checkbox(<String>{'iris:forge-26.1'}), '[-]');
    expect(
      forge.checkbox(<String>{'iris:forge-26.1', 'iris:forge-26.2'}),
      '[X]',
    );
    expect(forge.checkbox(<String>{'iris:fabric-26.1'}), '[ ]');
    expect(nodes.first.checkbox(forge.buildKeys.toSet()), '[-]');
    expect(nodes.first.checkbox(nodes.first.buildKeys.toSet()), '[X]');
    ProjectDashboardNode historical = nodes.singleWhere(
      (ProjectDashboardNode node) => node.key == 'iris:forge-previous',
    );
    expect(historical.checkbox(<String>{historical.key}), ' - ');
    ProjectDashboardFrame frame = _renderTree(nodes, lines: 32);
    expect(
      frame.checkboxes.values.map((ButtonSpan span) => span.id),
      isNot(contains(historical.key)),
    );
  });

  test('nested collapse preserves branch selections and sibling groups', () {
    List<ProjectDashboardRow> rows = projectDashboardRows(groupedCatalog, null);
    Set<String> collapsed = <String>{'iris:@forge'};
    List<ProjectDashboardNode> nodes = projectDashboardTree(rows, collapsed);
    ProjectDashboardNode forge = nodes.singleWhere(
      (ProjectDashboardNode node) => node.key == 'iris:@forge',
    );
    expect(forge.expanded, isFalse);
    expect(forge.buildKeys, <String>['iris:forge-26.1', 'iris:forge-26.2']);
    expect(forge.checkbox(<String>{'iris:forge-26.1'}), '[-]');
    expect(
      nodes.map((ProjectDashboardNode node) => node.key),
      isNot(contains('iris:forge-26.1')),
    );
    expect(
      nodes.map((ProjectDashboardNode node) => node.key),
      containsAll(<String>['iris:fabric-26.1', 'iris:neoforge-26.1']),
    );
    collapsed.add('iris:');
    expect(
      projectDashboardTree(
        rows,
        collapsed,
      ).map((ProjectDashboardNode node) => node.key),
      <String>['iris:', 'gloss:bukkit'],
    );
    collapsed.remove('iris:');
    expect(
      projectDashboardTree(
        rows,
        collapsed,
      ).map((ProjectDashboardNode node) => node.key),
      nodes.map((ProjectDashboardNode node) => node.key),
    );
  });

  test(
    'project checkboxes distinguish none, some, and all registered targets',
    () {
      List<ProjectDashboardNode> nodes = projectDashboardTree(
        projectDashboardRows(catalog, run),
        <String>{},
      );
      expect(nodes.first.checkbox(<String>{}), '[ ]');
      expect(nodes.first.checkbox(<String>{'iris:bukkit'}), '[-]');
      expect(
        nodes.first.checkbox(<String>{'iris:bukkit', 'iris:fabric-26.1'}),
        '[X]',
      );
      expect(nodes[1].checkbox(<String>{'iris:bukkit'}), '[X]');
      expect(nodes.last.checkbox(<String>{'iris:bukkit'}), '[ ]');
    },
  );

  test(
    'run history children remain visible without becoming build choices',
    () {
      List<ProjectDashboardNode> nodes = projectDashboardTree(
        projectDashboardRows(<Map<String, Object?>>[
          <String, Object?>{
            'id': 'iris',
            'name': 'Iris',
            'targets': <Object?>[
              <String, Object?>{'id': 'bukkit'},
            ],
          },
        ], run),
        <String>{},
      );
      expect(nodes.first.targets.length, 2);
      expect(nodes.first.buildKeys, <String>['iris:bukkit']);
      expect(nodes.first.checkbox(<String>{'iris:bukkit'}), '[X]');
      expect(nodes.last.target!.registered, isFalse);
      expect(nodes.last.buildKeys, isEmpty);
      expect(nodes.last.checkbox(<String>{'iris:fabric-26.1'}), ' - ');
      List<ProjectDashboardNode> historyOnly = projectDashboardTree(
        projectDashboardRows(<Map<String, Object?>>[], run),
        <String>{},
      );
      expect(
        historyOnly.map((ProjectDashboardNode node) => node.buildKeys),
        everyElement(isEmpty),
      );
      expect(
        historyOnly.map(
          (ProjectDashboardNode node) => node.checkbox(<String>{}),
        ),
        everyElement(' - '),
      );
    },
  );

  test('Ice project tree and controls keep their padded rows clickable', () {
    final theme = MonitorTheme.detect(
      env: {'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
      isTty: true,
    );
    final nodes = projectDashboardTree(
      projectDashboardRows(catalog, run),
      <String>{},
    );
    for (final width in [48, 80, 120, 160]) {
      final frame = _renderTree(
        nodes,
        theme: theme,
        columns: width,
        lines: 36,
        showOutput: true,
      );
      expect(frame.lines, hasLength(36));
      expect(frame.lines.map(Ansi.visibleLength).toSet(), {width});
      final toolbar = _toolbar(frame);
      expect(toolbar, hasLength(3));
      for (final row in toolbar.values) {
        expect(row.map((button) => button.id), containsAll(['b', 'm']));
        expect(row.last.colEnd, lessThanOrEqualTo(width));
      }
      expect(
        frame.lines[toolbar.keys.elementAt(1)],
        contains(theme.controlFill(ControlTone.go).background),
      );
      if (width >= 120) {
        final focus = frame.targetRows.entries.where((e) => e.value == 0);
        expect(focus, hasLength(3));
        for (final hit in focus) {
          expect(frame.lines[hit.key], contains(theme.selectionBar));
        }
        for (final hit in focus) {
          final span = frame.disclosures[hit.key]!;
          expect(span.id, nodes.first.key);
          expect(span.colEnd - span.colStart, 5);
          expect(
            span.colEnd,
            lessThan(frame.checkboxes[focus.elementAt(1).key]!.colStart),
          );
        }
        expect(frame.targetRows.values, [0, 0, 0, 1, 2]);
        expect(frame.lines[focus.last.key + 1], contains(theme.alternateRow));
      }
    }
  });

  test('tree rendering exposes selection, disclosure, and branch markers', () {
    ProjectDashboardFrame frame = renderProjectDashboard(
      columns: 120,
      lines: 32,
      nodes: projectDashboardTree(
        projectDashboardRows(catalog, run),
        <String>{},
      ),
      checked: <String>{'iris:bukkit'},
      limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
      selected: 0,
      run: run,
      logs: <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: DateTime.utc(2026),
    );
    final int all = frame.selectAllRow!;
    expect(frame.lines[all], contains('[-] ALL'));
    expect(frame.lines[all + 1], contains('> - [-] Iris'));
    expect(frame.lines[all + 2], contains('|-   [X] bukkit'));
    expect(frame.lines[all + 3], contains('`-   [ ] fabric-26.1'));
    expect(frame.targetRows.values, <int>[0, 1, 2]);
    ProjectDashboardFrame collapsed = renderProjectDashboard(
      columns: 80,
      lines: 24,
      nodes: projectDashboardTree(projectDashboardRows(catalog, run), <String>{
        'iris:',
      }),
      checked: <String>{'iris:bukkit', 'iris:fabric-26.1'},
      limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
      selected: 0,
      run: run,
      logs: <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: DateTime.utc(2026),
    );
    expect(collapsed.lines[4], contains('[X] ALL'));
    expect(collapsed.lines[5], contains('> + [X] Iris'));
    expect(collapsed.targetRows.values, <int>[0]);
  });

  test('paged target lists keep the project and focused child visible', () {
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(<Map<String, Object?>>[
        <String, Object?>{
          'id': 'matrix',
          'name': 'Matrix',
          'targets': <Object?>[
            for (int index = 1; index <= 60; index++)
              <String, Object?>{'id': 'target-$index'},
          ],
        },
      ], null),
      <String>{},
    );
    for ((int, int, int) size in <(int, int, int)>[
      (48, 14, 9),
      (80, 24, 11),
      (120, 32, 45),
    ]) {
      ProjectDashboardFrame frame = renderProjectDashboard(
        columns: size.$1,
        lines: size.$2,
        nodes: nodes,
        checked: <String>{'matrix:target-${size.$3}'},
        limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
        selected: size.$3,
        run: null,
        logs: <String>[],
        notice: '',
        stale: false,
        theme: MonitorTheme.plainAscii(),
        now: DateTime.utc(2026),
      );
      expect(frame.lines.length, size.$2);
      expect(frame.lines.map(Ansi.visibleLength), everyElement(size.$1));
      expect(frame.targetRows.values.first, 0);
      expect(frame.targetRows.values, contains(size.$3));
      expect(frame.targetRows.values.toSet().length, frame.targetRows.length);
      for (MapEntry<int, int> hit in frame.targetRows.entries) {
        ProjectDashboardNode node = nodes[hit.value];
        expect(
          frame.lines[hit.key],
          contains(node.isProject ? 'Matrix (60)' : node.target!.target),
        );
        if (hit.value == size.$3) {
          expect(frame.lines[hit.key], matches(RegExp(r'>.*\[X\]')));
        }
      }
    }
  });

  test('deep paging keeps both ancestors and the focused leaf visible', () {
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(<Map<String, Object?>>[
        groupedCatalog.last,
        <String, Object?>{
          'id': 'matrix',
          'name': 'Matrix',
          'targets': <Object?>[
            <String, Object?>{'id': 'bukkit'},
            for (int index = 1; index <= 60; index++)
              <String, Object?>{'id': 'forge-$index'},
            <String, Object?>{'id': 'api'},
          ],
        },
      ], null),
      <String>{},
    );
    for ((int, int) size in <(int, int)>[(48, 14), (80, 24), (120, 32)]) {
      for (String focused in <String>[
        'matrix:forge-1',
        'matrix:forge-30',
        'matrix:forge-60',
      ]) {
        int selected = nodes.indexWhere(
          (ProjectDashboardNode node) => node.key == focused,
        );
        ProjectDashboardFrame frame = _renderTree(
          nodes,
          columns: size.$1,
          lines: size.$2,
          selected: selected,
          checked: <String>{focused},
        );
        List<String> visible = frame.targetRows.values
            .map((int index) => nodes[index].key)
            .toList(growable: false);
        expect(
          visible,
          containsAllInOrder(<String>['matrix:', 'matrix:@forge', focused]),
        );
        expect(visible.toSet().length, visible.length);
        expect(frame.lines.length, size.$2);
        expect(frame.lines.map(Ansi.visibleLength), everyElement(size.$1));
        int focusedRow = frame.targetRows.entries
            .singleWhere((MapEntry<int, int> hit) => hit.value == selected)
            .key;
        ButtonSpan checkbox = frame.checkboxes[focusedRow]!;
        expect(checkbox.id, focused);
        expect(
          Ansi.strip(
            frame.lines[focusedRow],
          ).substring(checkbox.colStart, checkbox.colEnd),
          '[X]',
        );
        expect(
          Ansi.strip(frame.lines[focusedRow]).substring(0, checkbox.colStart),
          contains('>'),
        );
      }
    }
  });

  test('checkbox and disclosure spans match text at every tree depth', () {
    for (bool ascii in <bool>[true, false]) {
      for (int columns in <int>[48, 80, 120]) {
        for (Set<String> checked in <Set<String>>[
          <String>{},
          <String>{'iris:fabric-26.1'},
          <String>{
            for (ProjectDashboardRow row in projectDashboardRows(
              groupedCatalog,
              null,
            ))
              row.key,
          },
        ]) {
          List<ProjectDashboardNode> nodes = projectDashboardTree(
            projectDashboardRows(groupedCatalog, null),
            <String>{'iris:@forge'},
          );
          ProjectDashboardFrame frame = _renderTree(
            nodes,
            columns: columns,
            lines: 32,
            selected: 3,
            checked: checked,
            theme: ascii ? MonitorTheme.plainAscii() : MonitorTheme.plain(),
          );
          expect(frame.lines.map(Ansi.visibleLength), everyElement(columns));
          expect(frame.checkboxes.length, frame.targetRows.length + 1);
          expect(frame.checkboxes[frame.selectAllRow]!.id, 'all');
          Map<int, int> checkboxColumns = <int, int>{};
          for (MapEntry<int, ButtonSpan> hit in frame.checkboxes.entries) {
            ButtonSpan span = hit.value;
            String row = Ansi.strip(frame.lines[hit.key]);
            expect(span.colStart, greaterThanOrEqualTo(0));
            expect(span.colEnd, lessThanOrEqualTo(columns));
            expect(span.colEnd - span.colStart, 3);
            String mark = row.substring(span.colStart, span.colEnd);
            if (span.id == 'all') {
              expect(
                mark,
                checked.isEmpty
                    ? '[ ]'
                    : checked.length == 8
                    ? '[X]'
                    : '[-]',
              );
            } else {
              ProjectDashboardNode node = nodes[frame.targetRows[hit.key]!];
              expect(span.id, node.key);
              expect(mark, node.checkbox(checked));
              checkboxColumns[node.depth] = span.colStart;
              expect(row.indexOf(mark), span.colStart);
              expect(frame.disclosures.containsKey(hit.key), node.isBranch);
            }
          }
          expect(checkboxColumns.keys.toSet(), <int>{0, 1, 2});
          expect(checkboxColumns[1]! - checkboxColumns[0]!, 3);
          expect(checkboxColumns[2]! - checkboxColumns[1]!, 3);
          for (MapEntry<int, ButtonSpan> hit in frame.disclosures.entries) {
            ProjectDashboardNode node = nodes[frame.targetRows[hit.key]!];
            String row = Ansi.strip(frame.lines[hit.key]);
            ButtonSpan span = hit.value;
            expect(span.id, node.key);
            expect(span.colEnd - span.colStart, 3);
            expect(
              span.colEnd,
              lessThanOrEqualTo(frame.checkboxes[hit.key]!.colStart),
            );
            String glyph = row.substring(span.colStart, span.colEnd);
            expect(glyph, node.expanded ? (ascii ? ' - ' : ' − ') : ' + ');
          }
        }
      }
    }
  });

  test('tree occupies full body until the output pane is requested', () {
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(<Map<String, Object?>>[
        <String, Object?>{
          'id': 'matrix',
          'name': 'Matrix',
          'targets': <Object?>[
            for (int index = 1; index <= 50; index++)
              <String, Object?>{'id': 'target-$index'},
          ],
        },
      ], null),
      <String>{},
    );
    for (int columns in <int>[48, 80, 120]) {
      ProjectDashboardFrame full = _renderTree(
        nodes,
        columns: columns,
        lines: 24,
      );
      ProjectDashboardFrame output = _renderTree(
        nodes,
        columns: columns,
        lines: 24,
        showOutput: true,
      );
      expect(full.lines.join('\n'), isNot(contains('compiler output marker')));
      expect(output.lines.join('\n'), contains('compiler output marker'));
      expect(full.lines.length, 24);
      expect(output.lines.length, 24);
      expect(full.lines.map(Ansi.visibleLength), everyElement(columns));
      expect(output.lines.map(Ansi.visibleLength), everyElement(columns));
      expect(full.targetRows.length, greaterThan(output.targetRows.length));
      expect(full.logView, isNull);
      expect(output.logView!.top, greaterThan(output.targetRows.keys.last));
    }
  });

  test('single-target catalogs retain totals and all-selection controls', () {
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(<Map<String, Object?>>[groupedCatalog.last], null),
      <String>{},
    );
    ProjectDashboardFrame frame = _renderTree(
      nodes,
      checked: <String>{'gloss:bukkit'},
    );
    expect(nodes.single.isBranch, isFalse);
    expect(frame.targetRows.values, <int>[0]);
    expect(frame.disclosures, isEmpty);
    expect(frame.lines.join('\n'), contains('PROJECTS / 1 TARGET '));
    expect(frame.checkboxes.values.map((ButtonSpan span) => span.id), <String>[
      'all',
      'gloss:bukkit',
    ]);
    for (MapEntry<int, ButtonSpan> hit in frame.checkboxes.entries) {
      expect(
        Ansi.strip(
          frame.lines[hit.key],
        ).substring(hit.value.colStart, hit.value.colEnd),
        '[X]',
      );
    }
    expect(
      _toolbar(frame).values.single.map((ButtonSpan span) => span.id),
      contains('b'),
    );
  });

  test('short stacked trees give spare rows to output', () {
    for (List<Map<String, Object?>> projects in <List<Map<String, Object?>>>[
      <Map<String, Object?>>[groupedCatalog.last],
      groupedCatalog,
    ]) {
      List<ProjectDashboardNode> nodes = projectDashboardTree(
        projectDashboardRows(projects, null),
        <String>{'iris:'},
      );
      int outputCapacity = 18 - (nodes.length + 3) - 2;
      ProjectDashboardFrame frame = _renderTree(
        nodes,
        showOutput: true,
        logs: <String>[
          for (int index = 1; index <= outputCapacity; index++) 'line $index',
        ],
      );
      expect(frame.lines.length, 24);
      expect(frame.targetRows.length, nodes.length);
      expect(frame.lines.map(Ansi.visibleLength), everyElement(80));
      expect(
        frame.lines[frame.targetRows.keys.last + 2],
        contains('BUILD LOG'),
      );
      expect(frame.lines.join('\n'), contains('line 1 '));
      expect(frame.lines.join('\n'), contains('line $outputCapacity '));
    }
  });

  test('wide terminals stack the full project table above the build log', () {
    for (int columns in <int>[120, 180, 240]) {
      List<ProjectDashboardNode> nodes = projectDashboardTree(
        projectDashboardRows(groupedCatalog, null),
        <String>{'iris:'},
      );
      ProjectDashboardFrame frame = _renderTree(
        nodes,
        columns: columns,
        showOutput: true,
      );
      expect(
        frame.lines[frame.targetRows.keys.first - 1],
        isNot(contains('TIME')),
      );
      expect(
        frame.lines[frame.targetRows.keys.first - 1],
        isNot(contains('DETAIL')),
      );
      final header = frame.lines.indexWhere((row) => row.contains('BUILD LOG'));
      expect(header, greaterThan(frame.targetRows.keys.last));
      expect(
        frame.lines[header + 1].trimLeft(),
        startsWith('| compiler output marker'),
      );
      expect(frame.lines[header], contains('[t Hide]'));
      for (MapEntry<int, int> hit in frame.targetRows.entries) {
        expect(frame.lines[hit.key], contains(nodes[hit.value].displayLabel));
      }
      expect(frame.lines.map(Ansi.visibleLength), everyElement(columns));
    }
    List<ProjectDashboardNode> longNames = projectDashboardTree(
      projectDashboardRows(<Map<String, Object?>>[
        <String, Object?>{
          'id': 'extended',
          'name': 'Extended project with a long display name',
          'targets': <Object?>[
            <String, Object?>{'id': 'bukkit'},
          ],
        },
      ], null),
      <String>{},
    );
    ProjectDashboardFrame bounded = _renderTree(
      longNames,
      columns: 120,
      showOutput: true,
    );
    expect(
      bounded.lines[bounded.targetRows.keys.first],
      contains('Extended project with a long display name'),
    );
    ButtonSpan checkbox = bounded.checkboxes[bounded.targetRows.keys.first]!;
    expect(
      bounded.lines[bounded.targetRows.keys.first].substring(
        checkbox.colStart,
        checkbox.colEnd,
      ),
      '[ ]',
    );
  });

  test('the log stripes wrapped rows and clamps scroll at the oldest page', () {
    final nodes = projectDashboardTree(
      projectDashboardRows([groupedCatalog.last], null),
      {},
    );
    final theme = MonitorTheme.detect(
      env: {'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
      isTty: true,
    );
    for (final (width, height) in [(56, 18), (80, 24), (120, 36), (180, 40)]) {
      ProjectDashboardFrame page(int offset) => _renderTree(
        nodes,
        columns: width,
        lines: height,
        theme: theme,
        showOutput: true,
        logs: ['start', 'x' * (width - (width < 104 ? 4 : 6)) * 40, 'finish'],
        logOffset: offset,
      );
      final live = page(0);
      final view = live.logView!;
      expect(view.top, greaterThan(live.targetRows.keys.last));
      expect(view.bottom, lessThan(_toolbar(live).keys.first));
      expect(live.lines[view.bottom - 1], contains('finish'));
      expect(live.lines[view.top + 1], isNot(contains(theme.alternateRow)));
      expect(live.lines[view.top + 2], contains(theme.alternateRow));
      expect(page(1).lines.join(), isNot(contains('finish')));
      final oldest = page(500);
      expect(oldest.lines[view.top + 1], contains('start'));
      expect(oldest.logView!.offset, 42 - view.capacity);
      expect(oldest.lines.map(Ansi.visibleLength), everyElement(width));
    }
  });

  test('output wraps long failures and paths without dropping their ends', () {
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(<Map<String, Object?>>[groupedCatalog.last], null),
      <String>{},
    );
    String failure =
        'Could not resolve a required artifact because the remote repository '
        'rejected the request while resolving the selected build target.';
    String path = '/builds/${'long-directory/' * 12}missing-artifact.jar';
    for (int columns in <int>[48, 80, 120, 180]) {
      ProjectDashboardFrame frame = _renderTree(
        nodes,
        columns: columns,
        lines: 32,
        showOutput: true,
        logs: <String>['\x1b[2J$failure\x07', '', path],
      );
      final log = frame.logView!;
      final int inset = columns < 104 ? 2 : 3;
      List<String> content = frame.lines
          .sublist(log.top + 1, log.bottom)
          .map(
            (String line) => line.substring(inset, columns - inset).trimRight(),
          )
          .toList(growable: false);
      expect(content.join(' '), contains(failure));
      expect(content.join(), contains(path));
      expect(content, contains(''));
      expect(frame.lines.join('\n'), isNot(contains('\x1b')));
      expect(frame.lines.map(Ansi.visibleLength), everyElement(columns));
    }
  });

  test('wrapped output follows the latest lines when the pane fills', () {
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(<Map<String, Object?>>[groupedCatalog.last], null),
      <String>{},
    );
    ProjectDashboardFrame frame = _renderTree(
      nodes,
      columns: 48,
      lines: 14,
      showOutput: true,
      logs: <String>['old output', '${'x' * 150} final failure'],
    );
    expect(frame.lines.join('\n'), contains('final failure'));
    expect(frame.lines.join('\n'), isNot(contains('old output')));
    expect(frame.lines.map(Ansi.visibleLength), everyElement(48));
  });

  test('collapsed projects expose failed child status and target count', () {
    Map<String, Object?> failedRun = <String, Object?>{
      ...run,
      'jobs': <Object?>[
        <String, Object?>{
          'key': 'iris:bukkit',
          'project': 'iris',
          'target': 'bukkit',
          'status': 'failed',
        },
        ...projectMaps(run['jobs']),
      ],
    };
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(catalog, failedRun),
      <String>{'iris:'},
    );
    ProjectDashboardFrame frame = renderProjectDashboard(
      columns: 80,
      lines: 24,
      nodes: nodes,
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
      selected: 0,
      run: failedRun,
      logs: <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: DateTime.utc(2026),
    );
    expect(nodes.single.status, 'failed');
    expect(frame.targetRows.values, <int>[0]);
    String projectLine = frame.lines[frame.targetRows.keys.single];
    expect(projectLine, contains('+ [ ] Iris (2)'));
    expect(projectLine, contains('failed'));
  });

  test('Unicode terminals render connected child branches', () {
    ProjectDashboardFrame frame = renderProjectDashboard(
      columns: 120,
      lines: 32,
      nodes: projectDashboardTree(
        projectDashboardRows(catalog, run),
        <String>{},
      ),
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
      selected: 0,
      run: run,
      logs: <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plain(),
      now: DateTime.utc(2026),
    );
    final int all = frame.selectAllRow!;
    expect(frame.lines[all + 2], contains('├─   [ ] bukkit'));
    expect(frame.lines[all + 3], contains('└─   [ ] fabric-26.1'));
    expect(frame.lines.map(Ansi.visibleLength), everyElement(120));
  });

  test('nested connectors continue only through remaining sibling groups', () {
    List<ProjectDashboardNode> nodes = projectDashboardTree(
      projectDashboardRows(groupedCatalog, null),
      <String>{},
    );
    for (bool ascii in <bool>[true, false]) {
      ProjectDashboardFrame frame = _renderTree(
        nodes,
        lines: 32,
        theme: ascii ? MonitorTheme.plainAscii() : MonitorTheme.plain(),
      );
      for ((String, String, String) example in <(String, String, String)>[
        ('iris:fabric-26.1', '|  |- ', '│  ├─ '),
        ('iris:fabric-26.2', '|  `- ', '│  └─ '),
        ('iris:neoforge-26.1', '   |- ', '   ├─ '),
        ('iris:neoforge-26.2', '   `- ', '   └─ '),
      ]) {
        int row = frame.targetRows.entries
            .singleWhere(
              (MapEntry<int, int> hit) => nodes[hit.value].key == example.$1,
            )
            .key;
        expect(
          Ansi.strip(frame.lines[row]),
          contains(ascii ? example.$2 : example.$3),
        );
      }
    }
  });

  test(
    'select-all state ignores checked targets outside the current catalog',
    () {
      List<ProjectDashboardNode> nodes = projectDashboardTree(
        projectDashboardRows(<Map<String, Object?>>[groupedCatalog.last], null),
        <String>{},
      );
      for ((Set<String>, String) selection in <(Set<String>, String)>[
        (<String>{'removed:bukkit'}, '[ ]'),
        (<String>{'gloss:bukkit', 'removed:bukkit'}, '[X]'),
      ]) {
        ProjectDashboardFrame frame = _renderTree(nodes, checked: selection.$1);
        ButtonSpan all = frame.checkboxes[frame.selectAllRow]!;
        String row = Ansi.strip(frame.lines[frame.selectAllRow!]);
        expect(row.substring(all.colStart, all.colEnd), selection.$2);
      }
    },
  );

  test('frames fit narrow and wide terminals', () {
    for ((int, int) size in <(int, int)>[
      (1, 1),
      (40, 10),
      (48, 14),
      (80, 24),
      (120, 32),
      (180, 50),
    ]) {
      ProjectDashboardFrame frame = renderProjectDashboard(
        columns: size.$1,
        lines: size.$2,
        nodes: projectDashboardTree(
          projectDashboardRows(catalog, run),
          <String>{},
        ),
        checked: <String>{},
        limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
        selected: 1,
        run: run,
        logs: <String>['compile started', 'x' * 300],
        notice: 'State refreshed',
        stale: false,
        theme: MonitorTheme.plainAscii(),
        now: DateTime.utc(2026, 1, 1, 0, 1, 5),
      );
      expect(frame.lines.length, size.$2);
      expect(frame.lines.map(Ansi.visibleLength), everyElement(size.$1));
      if (size.$1 >= 48 && size.$2 >= 14) {
        expect(frame.lines.join('\n'), contains('3 jobs  12288 MiB'));
        expect(frame.targetRows.values, contains(1));
        expect(
          frame.lines[frame.targetRows.entries
              .firstWhere((MapEntry<int, int> entry) => entry.value == 1)
              .key],
          contains('bukkit'),
        );
      }
    }
  });

  test('the buttons and Back stay visible at narrow widths', () {
    for ((int, int) size in <(int, int)>[(48, 14), (80, 24)]) {
      ProjectDashboardFrame frame = renderProjectDashboard(
        columns: size.$1,
        lines: size.$2,
        nodes: projectDashboardTree(
          projectDashboardRows(catalog, <String, Object?>{
            'id': 'run-2',
            'status': 'failed',
            'jobs': <Object?>[
              <String, Object?>{'key': 'iris:bukkit', 'status': 'succeeded'},
              <String, Object?>{'key': 'iris:fabric-26.1', 'status': 'failed'},
            ],
          }),
          <String>{},
        ),
        checked: <String>{},
        limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
        selected: 0,
        run: run,
        logs: <String>[],
        notice: '',
        stale: false,
        theme: MonitorTheme.plainAscii(),
        now: DateTime.utc(2026),
      );
      final MapEntry<int, List<ButtonSpan>> toolbar = _toolbar(
        frame,
      ).entries.single;
      expect(toolbar.key, size.$2 - 3);
      final List<ButtonSpan> buttons = toolbar.value;
      const Map<String, String> labels = <String, String>{
        'b': 'Build',
        'd': 'Deliver',
        'r': 'Rebuild failed',
        'm': 'More v',
      };
      expect(buttons.map((ButtonSpan button) => button.id), <String>[
        'b',
        'd',
        'r',
        'm',
      ]);
      final String row = frame.lines[toolbar.key];
      for (final ButtonSpan button in buttons) {
        final String control = row.substring(button.colStart, button.colEnd);
        expect(control, startsWith('['));
        expect(control, endsWith(']'));
        expect(control, contains(labels[button.id]));
        if (size.$1 >= 80) expect(control, contains('${button.id}  '));
      }
      // The first button starts level with the text above it.
      expect(buttons.first.colStart, 2);
      expect(frame.lines.last, startsWith('  t Log'));
      expect(frame.lines.last, contains('? Keys'));
      expect(frame.lines.last, contains('q Back'));
    }
  });

  test('empty catalogs render Build disabled without a clickable span', () {
    ProjectDashboardFrame frame = renderProjectDashboard(
      columns: 80,
      lines: 24,
      nodes: <ProjectDashboardNode>[],
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
      selected: 0,
      run: null,
      logs: <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: DateTime.utc(2026),
    );
    final MapEntry<int, List<ButtonSpan>> toolbar = _toolbar(
      frame,
    ).entries.single;
    expect(frame.lines[toolbar.key], contains('b  Build'));
    expect(toolbar.value.map((ButtonSpan button) => button.id), <String>[
      'i',
      's',
      'm',
    ]);
    expect(frame.lines.join(), isNot(contains('ALL')));
  });

  test('stale state retains targets and gives a recovery message', () {
    ProjectDashboardFrame frame = renderProjectDashboard(
      columns: 100,
      lines: 24,
      nodes: projectDashboardTree(
        projectDashboardRows(catalog, run),
        <String>{},
      ),
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
      selected: 0,
      run: run,
      logs: <String>[],
      notice: 'Project state unavailable. Retrying.',
      stale: true,
      theme: MonitorTheme.plainAscii(),
      now: DateTime.utc(2026),
    );
    expect(frame.lines.join('\n'), contains('Iris'));
    expect(
      frame.lines.join('\n'),
      contains('STALE: Project state unavailable. Retrying.'),
    );
  });

  test('log and identity text cannot inject terminal controls', () {
    expect(projectText('\x1b[2Jhidden\r\n\x07'), 'hidden');
    expect(projectOutputText('\x1b[2Jfirst\r\nsecond\x07'), 'first\nsecond');
  });

  Map<String, Object?> job(
    String project,
    String target,
    String status, {
    Map<String, Object?> extra = const <String, Object?>{},
  }) => <String, Object?>{
    'key': '$project:$target',
    'project': project,
    'target': target,
    'status': status,
    ...extra,
  };

  test('rows show each target\'s latest result across kept runs', () {
    Map<String, Object?> newest = <String, Object?>{
      'id': 'run-new',
      'status': 'succeeded',
      'jobs': <Object?>[job('iris', 'bukkit', 'succeeded')],
    };
    Map<String, Object?> older = <String, Object?>{
      'id': 'run-old',
      'status': 'failed',
      'jobs': <Object?>[
        job('iris', 'bukkit', 'failed'),
        job('iris', 'fabric-26.1', 'failed'),
        job('gone', 'bukkit', 'succeeded'),
      ],
    };
    List<ProjectDashboardRow> rows = projectDashboardRows(
      catalog,
      newest,
      earlier: <Map<String, Object?>>[older],
    );
    expect(
      rows.map((ProjectDashboardRow row) => '${row.key}=${row.status}'),
      <String>['iris:bukkit=succeeded', 'iris:fabric-26.1=failed'],
    );
    expect(rows.map((ProjectDashboardRow row) => row.runId), <String>[
      'run-new',
      'run-old',
    ]);
  });

  test('rows prefer live builds, then started ones, over queued runs', () {
    Map<String, Object?> started(String status) => <String, Object?>{
      'startedAt': '2026-01-01T00:00:00Z',
      'status': status,
    };
    Map<String, Object?> queued = <String, Object?>{
      'id': 'run-queued',
      'status': 'queued',
      'jobs': <Object?>[
        job('iris', 'bukkit', 'queued'),
        job('iris', 'fabric-26.1', 'queued'),
      ],
    };
    Map<String, Object?> live = <String, Object?>{
      'id': 'run-live',
      'status': 'running',
      'jobs': <Object?>[
        job('iris', 'bukkit', 'running', extra: started('running')),
      ],
    };
    List<ProjectDashboardRow> rows = projectDashboardRows(
      catalog,
      queued,
      earlier: <Map<String, Object?>>[live],
    );
    expect(
      rows.map(
        (ProjectDashboardRow row) => '${row.key}=${row.status}=${row.runId}',
      ),
      <String>[
        'iris:bukkit=running=run-live',
        'iris:fabric-26.1=queued=run-queued',
      ],
    );

    Map<String, Object?> cancelled = <String, Object?>{
      'id': 'run-cancelled',
      'status': 'cancelled',
      'jobs': <Object?>[
        job('iris', 'bukkit', 'cancelled'),
        job('iris', 'fabric-26.1', 'blocked'),
      ],
    };
    Map<String, Object?> good = <String, Object?>{
      'id': 'run-good',
      'status': 'succeeded',
      'jobs': <Object?>[
        job('iris', 'bukkit', 'succeeded', extra: started('succeeded')),
        job('iris', 'fabric-26.1', 'succeeded', extra: started('succeeded')),
      ],
    };
    rows = projectDashboardRows(
      catalog,
      cancelled,
      earlier: <Map<String, Object?>>[good],
      retained: <String>{'iris:bukkit'},
    );
    expect(
      rows.map(
        (ProjectDashboardRow row) =>
            '${row.key}=${row.status}=${row.runId}=${row.deliverable}',
      ),
      <String>[
        'iris:bukkit=succeeded=run-good=true',
        'iris:fabric-26.1=blocked=run-cancelled=false',
      ],
    );
  });

  test('Deliver follows kept jars rather than the newest result', () {
    List<String> buttons(Set<String> retained) => _toolbar(
      renderProjectDashboard(
        columns: 100,
        lines: 24,
        nodes: projectDashboardTree(
          projectDashboardRows(catalog, <String, Object?>{
            'id': 'run-cancelled',
            'status': 'cancelled',
            'jobs': <Object?>[job('iris', 'bukkit', 'cancelled')],
          }, retained: retained),
          <String>{},
        ),
        checked: <String>{},
        limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
        selected: 0,
        run: null,
        logs: <String>[],
        notice: '',
        stale: false,
        theme: MonitorTheme.plainAscii(),
        now: DateTime.utc(2026),
      ),
    ).values.single.map((ButtonSpan button) => button.id).toList();
    expect(buttons(<String>{'iris:bukkit'}), contains('d'));
    expect(buttons(<String>{}), isNot(contains('d')));
  });

  test('run labels name projects, outcome and age', () {
    DateTime now = DateTime.utc(2026, 1, 1, 12);
    Map<String, Object?> run = <String, Object?>{
      'id': 'run-1',
      'status': 'failed',
      'createdAt': '2026-01-01T09:00:00Z',
      'projects': <Object?>[
        <String, Object?>{'id': 'iris', 'name': 'Iris'},
        <String, Object?>{'id': 'adapt', 'name': 'Adapt'},
      ],
      'jobs': <Object?>[
        for (int index = 0; index < 39; index++)
          job('iris', 't$index', 'succeeded'),
        job('iris', 'bad', 'failed'),
        job('adapt', 'bukkit', 'blocked'),
      ],
    };
    expect(
      projectRunLabel(run, now),
      'Iris, Adapt - 2 failed, 39 built; 39 not delivered - 3h ago',
    );
    expect(
      projectRunLabel(<String, Object?>{
        'status': 'running',
        'createdAt': '2026-01-01T11:59:30Z',
        'jobs': <Object?>[
          job('iris', 'bukkit', 'succeeded'),
          job('react', 'bukkit', 'running'),
          job('gloss', 'bukkit', 'queued'),
          job('rift', 'bukkit', 'queued'),
        ],
      }, now),
      'iris, react +2 - 1/4: 1 running, 2 queued, 1 built - just now',
    );
    expect(
      projectRunLabel(<String, Object?>{
        'status': 'succeeded',
        'createdAt': '2025-12-30T12:00:00Z',
        'projects': <Object?>[
          <String, Object?>{'id': 'iris', 'name': 'Iris'},
        ],
        'jobs': <Object?>[
          job(
            'iris',
            'bukkit',
            'succeeded',
            extra: <String, Object?>{'deliveryWarning': 'Instance running'},
          ),
        ],
      }, now),
      'Iris - 1 built; 1 delivery failed - 2d ago',
    );
  });

  test('the run header shows the run label instead of its ID', () {
    ProjectDashboardFrame frame = renderProjectDashboard(
      columns: 100,
      lines: 24,
      nodes: projectDashboardTree(
        projectDashboardRows(catalog, run),
        <String>{},
      ),
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
      selected: 0,
      run: <String, Object?>{
        ...run,
        'createdAt': '2026-01-01T00:00:00Z',
        'projects': <Object?>[
          <String, Object?>{'id': 'iris', 'name': 'Iris'},
        ],
      },
      logs: <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: DateTime.utc(2026, 1, 1, 0, 0, 30),
    );
    expect(frame.lines[1], startsWith('  RUNNING  0/1: 1 running / Iris'));
    expect(frame.lines[1], isNot(contains('run-1')));
  });

  test('a failure summary stays at the top of a long output', () {
    ProjectDashboardFrame frame = renderProjectDashboard(
      columns: 100,
      lines: 30,
      nodes: projectDashboardTree(
        projectDashboardRows(catalog, run),
        <String>{},
      ),
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
      selected: 1,
      run: run,
      logs: <String>[for (int index = 0; index < 200; index++) 'line $index'],
      summary: (
        title: 'What went wrong:',
        lines: <String>["Execution failed for task ':compileJava'."],
        tone: ProjectSummaryTone.failure,
      ),
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: DateTime.utc(2026),
    );
    String text = frame.lines.join('\n');
    int title = text.indexOf('What went wrong:');
    expect(title, greaterThan(0));
    expect(
      text.indexOf("Execution failed for task ':compileJava'."),
      greaterThan(title),
    );
    expect(text.indexOf('line 199'), greaterThan(title));
    expect(text, isNot(contains('line 0\n')));
  });

  test('output wrapping measures wide characters by columns', () {
    ProjectDashboardFrame frame = renderProjectDashboard(
      columns: 60,
      lines: 30,
      nodes: projectDashboardTree(
        projectDashboardRows(catalog, run),
        <String>{},
      ),
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
      selected: 1,
      run: run,
      logs: <String>['界' * 80],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: DateTime.utc(2026),
      showOutput: true,
    );
    expect(frame.lines.map(Ansi.visibleLength), everyElement(60));
    List<String> wide = frame.lines
        .where((String line) => line.contains('界'))
        .toList();
    expect(wide.length, greaterThanOrEqualTo(3));
    expect(
      wide
          .map((String line) => '界'.allMatches(line).length)
          .reduce((int a, int b) => a + b),
      80,
    );
  });

  test('narrow terminal notices wrap by visible columns', () {
    ProjectDashboardFrame frame = renderProjectDashboard(
      columns: 30,
      lines: 10,
      nodes: <ProjectDashboardNode>[],
      checked: <String>{},
      limits: ProjectBuildLimits(jobs: 3, memoryMiB: 12288, workers: 6),
      selected: 0,
      run: null,
      logs: <String>[],
      notice: '',
      stale: false,
      theme: MonitorTheme.plainAscii(),
      now: DateTime.utc(2026),
    );
    expect(frame.lines.map(Ansi.visibleLength), everyElement(30));
    expect(frame.lines[1], startsWith('[q Back] [m More v]'));
    expect(frame.buttons[1]!.map((ButtonSpan span) => span.id), <String>[
      'q',
      'm',
    ]);
  });

  group('command summaries', () {
    List<Map<String, Object?>> projects = <Map<String, Object?>>[
      <String, Object?>{
        'id': 'iris',
        'name': 'Iris',
        'targets': <Object?>[
          for (String id in <String>['bukkit', 'fabric-26.3', 'forge-26.3'])
            <String, Object?>{'id': id},
        ],
      },
      <String, Object?>{
        'id': 'adapt',
        'name': 'Adapt',
        'targets': <Object?>[
          <String, Object?>{'id': 'bukkit'},
        ],
      },
    ];
    String summary(
      List<String> arguments,
      Object? result, {
      int code = 0,
      List<String> errors = const <String>[],
    }) => projectCommandSummary(
      arguments,
      code: code,
      output: <String>[
        if (result != null) const JsonEncoder.withIndent('  ').convert(result),
      ],
      errors: errors,
      catalog: projects,
    );

    test('builds name what was queued', () {
      Map<String, Object?> queued = <String, Object?>{
        'id': 'run-1',
        'status': 'queued',
      };
      expect(
        summary(<String>['build', 'iris', '--target', 'bukkit'], queued),
        'Queued Iris bukkit',
      );
      expect(
        summary(<String>[
          'build',
          '--targets',
          'iris:bukkit,adapt:bukkit',
          '--changed',
        ], queued),
        'Queued Iris bukkit, Adapt bukkit',
      );
      expect(
        summary(<String>['build', 'iris', '--all-targets'], queued),
        'Queued Iris bukkit, Iris fabric-26.3, Iris forge-26.3',
      );
      expect(
        summary(<String>[
          'build',
          '--targets',
          'iris:bukkit,iris:fabric-26.3,iris:forge-26.3,adapt:bukkit',
        ], queued),
        'Queued 4 targets in 2 projects',
      );
    });

    test('deliveries name the jar and destination', () {
      expect(
        summary(
          <String>['deploy', '--to', 'dropins'],
          <String, Object?>{
            'destination': 'dropins',
            'actions': <Object?>[
              <String, Object?>{'action': 'replace', 'file': 'iris.jar'},
            ],
          },
        ),
        'Delivered iris.jar to dropins',
      );
      expect(
        summary(
          <String>['deploy', '--to', 'panel'],
          <String, Object?>{
            'destination': 'panel',
            'kind': 'remote',
            'server': 'Survival',
            'directory': '/plugins',
            'restarted': true,
            'actions': <Object?>[
              <String, Object?>{'action': 'upload', 'file': 'a.jar'},
              <String, Object?>{'action': 'upload', 'file': 'b.jar'},
            ],
          },
        ),
        'Uploaded 2 jars to Survival /plugins and restarted it',
      );
    });

    test('settings, scans and failures read as sentences', () {
      expect(
        summary(
          <String>['destination', 'desk', '--path', '/tmp'],
          <String, Object?>{'name': 'desk', 'kind': 'directory'},
        ),
        'Saved destination desk',
      );
      expect(
        summary(
          <String>['destination', 'desk', '--remove'],
          <String, Object?>{
            'removed': <String, Object?>{'name': 'desk'},
          },
        ),
        'Removed destination desk',
      );
      expect(
        summary(
          <String>['limits', '--jobs', '2'],
          <String, Object?>{
            'jobs': 2,
            'memoryMiB': 8192,
            'workers': 4,
            'cacheGiB': 40,
          },
        ),
        'Limits saved: 2 jobs, 8192 MiB, 4 workers, 40 GiB cache',
      );
      expect(
        summary(
          <String>['scan', '/src'],
          <String, Object?>{
            'projects': <Object?>[<String, Object?>{}, <String, Object?>{}],
          },
        ),
        'Scanned 2 projects',
      );
      expect(
        summary(
          <String>['deploy', '--to', 'dropins'],
          null,
          code: 1,
          errors: <String>['Instance must be stopped and unlocked: demo'],
        ),
        'Delivery failed: Instance must be stopped and unlocked: demo',
      );
    });
  });

  test('dashboard preferences survive a JSON round trip', () {
    ProjectBuildOptions options = ProjectBuildOptions.fromJson(
      <String, Object?>{'reuseUnchanged': true, 'packaging': 'local'},
    );
    expect(options.reuse, isTrue);
    expect(options.packaging, 'local');
    // Reuse is opt-in, and a value saved under the old key is not carried.
    expect(ProjectBuildOptions().reuse, isFalse);
    expect(
      ProjectBuildOptions.fromJson(<String, Object?>{'reuse': true}).reuse,
      isFalse,
    );
    expect(
      ProjectBuildOptions.fromJson(<String, Object?>{
        'packaging': 'bogus',
      }).packaging,
      'compact',
    );
    expect(options.toJson(), <String, Object?>{
      'reuseUnchanged': true,
      'packaging': 'local',
    });
  });

  test('delivered files count jars and resource packs apart', () {
    expect(projectFilesText(<String>['a.jar']), '1 jar');
    expect(projectFilesText(<String>['a.jar', 'b.jar']), '2 jars');
    expect(projectFilesText(<String>[]), '0 jars');
    expect(projectFilesText(<String>['a.zip']), '1 resource pack');
    expect(
      projectFilesText(<String>['a.jar', 'b.zip', 'c.ZIP']),
      '1 jar and 2 resource packs',
    );
  });
}
