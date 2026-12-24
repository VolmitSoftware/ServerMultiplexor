import '../../utils/terminal/popup_menu.dart';
import 'project_dashboard_model.dart';
import 'project_dashboard_selection.dart';

/// A row that presses [key]. One with a [blocked] reason shows it and
/// cannot run.
PopupItem _press(
  String key,
  String label, {
  String value = '',
  String? blocked,
  bool danger = false,
  bool? checked,
}) => PopupItem(
  id: key,
  key: key,
  label: label,
  value: blocked ?? value,
  enabled: blocked == null,
  danger: danger,
  checked: checked,
);

/// Everything the dashboard can do with [selection], by the key that does
/// the same without a menu.
List<PopupItem> projectActionItems(ProjectDashboardSelection selection) {
  final ProjectDirectBuild? direct = selection.directBuild;
  final ProjectBuildOptions options =
      selection.options ?? ProjectBuildOptions();
  final String? idle = selection.activeRun == null ? 'not building' : null;
  final String? empty = selection.catalog.isEmpty ? 'no projects' : null;
  final Set<String> unfinished = projectUnfinishedStates.intersection(<String>{
    for (ProjectDashboardRow row in selection.rows) row.status,
  });
  return <PopupItem>[
    _press(
      'b',
      direct == null ? 'Build' : 'Build ${direct.name}',
      value: direct?.count ?? '',
      blocked: direct != null
          ? null
          : empty ?? (selection.row == null ? 'no target' : 'history only'),
    ),
    _press('B', 'Build options', blocked: empty),
    _press(
      'r',
      unfinished.isNotEmpty && unfinished.every((String s) => s == 'cancelled')
          ? 'Rebuild cancelled targets'
          : 'Rebuild failed targets',
      blocked: unfinished.isEmpty ? 'none failed' : null,
    ),
    _press(
      'd',
      'Deliver jars',
      blocked:
          selection.rows.any(
            (ProjectDashboardRow row) => row.status == 'succeeded',
          )
          ? null
          : 'none built',
    ),
    const PopupItem.separator(),
    _press('u', 'Reuse unchanged builds', checked: options.reuse),
    _press('T', 'Run tests', checked: !options.skipTests),
    _press('p', 'Build limits', value: selection.limits.summary),
    const PopupItem.separator(),
    _press(
      'l',
      'Full log',
      blocked: selection.row?.logPath.isNotEmpty ?? false ? null : 'no log',
    ),
    _press(
      'h',
      'Run history',
      blocked: selection.runs.isEmpty ? 'no runs' : null,
    ),
    _press('o', 'Destinations'),
    PopupItem(
      id: 'sources',
      label: 'Sources',
      children: <PopupItem>[
        _press(
          'g',
          selection.registered
              ? '${selection.projectName} source'
              : 'Project source',
          blocked: selection.registered ? null : 'no project',
        ),
        _press('s', 'Scan source folder'),
        _press('i', 'Convert Gradle project'),
      ],
    ),
    const PopupItem.separator(),
    _press('c', 'Cancel build', blocked: idle, danger: true),
    _press('k', 'Kill build and trash its files', blocked: idle, danger: true),
  ];
}

/// How the list and the log below it show.
List<PopupItem> projectViewItems({
  required bool logShown,
  required bool logged,
  required bool anyBranch,
  required bool anyTarget,
  required bool anyChecked,
}) => <PopupItem>[
  _press('t', 'Build log', checked: logShown),
  _press('l', 'Full log', blocked: logged ? null : 'no log'),
  const PopupItem.separator(),
  _press('e', 'Expand all', blocked: anyBranch ? null : 'no groups'),
  _press('z', 'Collapse all', blocked: anyBranch ? null : 'no groups'),
  const PopupItem.separator(),
  _press('a', 'Check all', blocked: anyTarget ? null : 'no targets'),
  _press('x', 'Uncheck all', blocked: anyChecked ? null : 'none checked'),
];
