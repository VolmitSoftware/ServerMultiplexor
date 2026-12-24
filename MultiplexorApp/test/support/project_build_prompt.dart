import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_dashboard_model.dart';
import 'package:multiplexor/services/projects/project_dashboard_tree.dart';
import 'package:multiplexor/services/projects/project_dashboard_prompts.dart';
import 'package:multiplexor/services/projects/project_dashboard_selection.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:multiplexor/utils/user_prompt.dart';

/// Options after the action: `destinations` adds a plugin 26.3 dropins
/// destination, `project` focuses the Wormholes branch with nothing checked,
/// `unchecked` focuses its first target with nothing checked, `empty` has no
/// projects, `logged` gives the newest run a log, and `failed-latest`, `failed-one-run` or `failed-two-runs` load runs where
/// the newest results of some targets failed.
Future<void> main(List<String> arguments) async {
  Ui.themeOverride = MonitorTheme.plainAscii();
  Set<String> options = arguments.skip(1).toSet();
  ProjectBuildOptions saved = ProjectBuildOptions();
  ProjectDashboardPrompts prompts = ProjectDashboardPrompts(
    (
      List<String> args, {
      required void Function(String) output,
      required void Function(String) error,
    }) async => 0,
  );
  Map<String, Object?> runtime(String platform) => <String, Object?>{
    'role': 'runtime',
    'platforms': <String>[platform],
    'minecraftVersions': <String>['26.3'],
  };
  List<Map<String, Object?>> catalog = <Map<String, Object?>>[
    <String, Object?>{
      'id': 'wormholes',
      'name': 'Wormholes',
      'targets': <Object?>[
        <String, Object?>{
          'id': 'bukkit',
          'artifacts': <Object?>[runtime('plugin')],
        },
        <String, Object?>{
          'id': 'fabric',
          'artifacts': <Object?>[runtime('fabric')],
        },
      ],
    },
    <String, Object?>{
      'id': 'react',
      'name': 'React',
      'targets': <Object?>[
        <String, Object?>{
          'id': 'bukkit',
          'artifacts': <Object?>[runtime('plugin')],
        },
      ],
    },
  ];
  Map<String, Object?> job(String key, String status) => <String, Object?>{
    'key': key,
    'project': key.split(':').first,
    'target': key.split(':').last,
    'status': status,
    if (options.contains('logged')) 'logPath': '/logs/$key.log',
  };
  List<Map<String, Object?>> runs = <Map<String, Object?>>[
    <String, Object?>{
      'id': 'run-two',
      'status': 'failed',
      'createdAt': '2026-01-02T00:00:00Z',
      'jobs': <Object?>[
        job(
          'wormholes:bukkit',
          options.contains('failed-one-run') ? 'succeeded' : 'failed',
        ),
        if (options.contains('failed-latest'))
          job('wormholes:fabric', 'failed'),
      ],
    },
    <String, Object?>{
      'id': 'run-one',
      'status': 'failed',
      'createdAt': '2026-01-01T00:00:00Z',
      'jobs': <Object?>[
        job('wormholes:bukkit', 'failed'),
        job('wormholes:fabric', 'failed'),
        job('react:bukkit', 'succeeded'),
      ],
    },
  ];
  List<ProjectDashboardRow> rows =
      options.contains('logged') ||
          options.any((String option) => option.startsWith('failed-'))
      ? projectDashboardRows(catalog, runs.first, earlier: runs.skip(1))
      : projectDashboardRows(catalog, null);
  ProjectDashboardNode branch = projectDashboardTree(rows, <String>{}).first;
  List<String>? result;
  try {
    result = await prompts.request(
      ProjectDashboardAction.values.byName(arguments.first),
      ProjectDashboardSelection(
        row: options.contains('project') || options.contains('empty')
            ? null
            : rows.first,
        node: options.contains('project') ? branch : null,
        run: runs.first,
        runs: runs,
        rows: options.contains('empty') ? const <ProjectDashboardRow>[] : rows,
        catalog: options.contains('empty')
            ? const <Map<String, Object?>>[]
            : catalog,
        limits: ProjectBuildLimits(
          jobs: 3,
          memoryMiB: 16384,
          workers: 6,
          auto: options.contains('auto'),
        ),
        checkedTargets:
            options.any(<String>{'project', 'unchecked', 'empty'}.contains)
            ? const <String>[]
            : const <String>['wormholes:bukkit', 'wormholes:fabric'],
        destinations: options.contains('destinations')
            ? const <Map<String, Object?>>[
                <String, Object?>{
                  'name': 'dropins',
                  'kind': 'dropins',
                  'platform': 'plugin',
                  'minecraft': '26.3',
                },
              ]
            : const <Map<String, Object?>>[],
        options: saved,
      ),
    );
  } on PromptBackNavigation {
    result = null;
  }
  stdout.writeln(
    'RESULT=${jsonEncode(<String, Object?>{'result': result, 'options': saved.toJson()})}',
  );
}
