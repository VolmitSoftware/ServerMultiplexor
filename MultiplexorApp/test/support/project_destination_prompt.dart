import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_dashboard_model.dart';
import 'package:multiplexor/services/projects/project_dashboard_prompts.dart';
import 'package:multiplexor/services/projects/project_dashboard_selection.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:multiplexor/utils/user_prompt.dart';

/// Options after the action: `failed-preview` fails the preview, `empty`
/// removes every destination, `unbuilt` leaves the target without a build,
/// `kept` cancels the newest run while the last good jars stay, and `pinned`
/// views run-one from history.
Future<void> main(List<String> arguments) async {
  Ui.themeOverride = MonitorTheme.plainAscii();
  Set<String> options = arguments.skip(1).toSet();
  List<List<String>> calls = <List<String>>[];
  ProjectDashboardPrompts prompts = ProjectDashboardPrompts((
    List<String> args, {
    required void Function(String) output,
    required void Function(String) error,
  }) async {
    calls.add(args);
    if (options.contains('failed-preview')) {
      error('Instance must be stopped and unlocked: demo');
      return 1;
    }
    output(
      jsonEncode(<String, Object?>{
        'destination': 'exports',
        'preview': true,
        'path': '/tmp/example-exports',
        'actions': <Object?>[
          <String, Object?>{
            'action': 'install',
            'file': 'wormholes.jar',
            'project': 'wormholes',
            'target': 'bukkit',
          },
        ],
        'skipped': <Object?>[],
      }),
    );
    return 0;
  });
  Map<String, Object?> run = <String, Object?>{
    'id': 'run-one',
    'status': 'succeeded',
    'jobs': <Object?>[
      <String, Object?>{
        'key': 'wormholes:bukkit',
        'project': 'wormholes',
        'target': 'bukkit',
        'status': options.contains('kept') ? 'cancelled' : 'succeeded',
      },
    ],
  };
  List<Map<String, Object?>> catalog = <Map<String, Object?>>[
    <String, Object?>{
      'id': 'wormholes',
      'name': 'Wormholes',
      'targets': <Object?>[
        <String, Object?>{'id': 'bukkit'},
      ],
    },
  ];
  List<ProjectDashboardRow> rows = projectDashboardRows(
    catalog,
    options.contains('unbuilt') ? null : run,
    retained: options.contains('kept') ? <String>{'wormholes:bukkit'} : null,
  );
  List<String>? result;
  try {
    result = await prompts.request(
      ProjectDashboardAction.values.byName(arguments.first),
      ProjectDashboardSelection(
        row: rows.single,
        run: run,
        runs: <Map<String, Object?>>[run],
        rows: rows,
        pinned: options.contains('pinned'),
        catalog: catalog,
        limits: ProjectBuildLimits(jobs: 2, memoryMiB: 8192, workers: 4),
        destinations: options.contains('empty')
            ? const <Map<String, Object?>>[]
            : <Map<String, Object?>>[
                <String, Object?>{
                  'name': 'exports',
                  'kind': 'directory',
                  'path': '/tmp/example-exports',
                  'platform': 'plugin',
                  'minecraft': '26.3',
                },
              ],
      ),
    );
  } on PromptBackNavigation {
    result = null;
  }
  stdout.writeln(
    'RESULT=${jsonEncode(<String, Object?>{'result': result, 'calls': calls})}',
  );
}
