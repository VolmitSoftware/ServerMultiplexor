import '../../utils/terminal/space.dart';
import 'project_build_limits.dart';
import 'project_dashboard_model.dart';
import 'project_dashboard_tree.dart';
import 'project_model.dart';

/// What `b` builds: the [name] and [count] a menu shows, and the arguments
/// for the build command.
typedef ProjectDirectBuild = ({
  String name,
  String count,
  List<String> scope,
  List<String> tail,
});

/// Everything an action needs to know about the dashboard it runs on.
class ProjectDashboardSelection {
  const ProjectDashboardSelection({
    required this.row,
    required this.run,
    required this.runs,
    required this.catalog,
    required this.limits,
    this.node,
    this.rows = const <ProjectDashboardRow>[],
    this.checkedTargets = const <String>[],
    this.destinations = const <Map<String, Object?>>[],
    this.pinned = false,
    this.space,
    this.options,
  });

  final ProjectDashboardRow? row;

  /// The run in the header: a run picked from history when [pinned],
  /// otherwise the newest.
  final Map<String, Object?>? run;
  final List<Map<String, Object?>> runs;
  final List<Map<String, Object?>> catalog;
  final ProjectBuildLimits limits;
  final ProjectDashboardNode? node;

  /// Every target row, each with its latest result.
  final List<ProjectDashboardRow> rows;
  final List<String> checkedTargets;
  final List<Map<String, Object?>> destinations;
  final bool pinned;
  final SpaceBackground? space;

  /// The dashboard's remembered build switches.
  final ProjectBuildOptions? options;

  String? get project => node?.project ?? row?.project;
  String? get projectName => node?.name ?? row?.name;
  bool get registered =>
      node == null ? row?.registered ?? false : node!.buildKeys.isNotEmpty;

  /// The run that cancel and kill act on.
  Map<String, Object?>? get activeRun {
    if (pinned) {
      return <String>{'queued', 'preparing', 'running'}.contains(run?['status'])
          ? run
          : null;
    }
    return runs
            .where(
              (Map<String, Object?> run) =>
                  run['status'] == 'running' || run['status'] == 'preparing',
            )
            .firstOrNull ??
        runs
            .where((Map<String, Object?> run) => run['status'] == 'queued')
            .firstOrNull;
  }

  /// The targets among [keys] the destinations take when they pick targets.
  List<String> forDestinations(List<String> keys) =>
      projectTargetsForDestinations(catalog, keys, destinations);

  /// The checked targets, else the focused one. A focused project or loader
  /// stands for the targets the destinations take, and for all of its
  /// targets when no destination picks any.
  ProjectDirectBuild? get directBuild {
    String counted(int count) => count == 1 ? '1 target' : '$count targets';
    if (checkedTargets.isNotEmpty) {
      return (
        name: 'checked',
        count: counted(checkedTargets.length),
        scope: <String>['--targets', checkedTargets.join(',')],
        tail: const <String>[],
      );
    }
    final ProjectDashboardRow? row = this.row;
    if (row != null) {
      return !row.registered
          ? null
          : (
              name: '${row.name} ${row.target}',
              count: '',
              scope: <String>[row.project],
              tail: <String>['--target', row.target],
            );
    }
    final ProjectDashboardNode? node = this.node;
    if (node == null || node.buildKeys.isEmpty) return null;
    final String name = node.isProject
        ? node.name
        : '${node.name} ${node.displayLabel}';
    final List<String> mine = forDestinations(node.buildKeys);
    if (mine.isNotEmpty) {
      return (
        name: name,
        count: '${mine.length} of ${counted(node.buildKeys.length)}',
        scope: <String>['--targets', mine.join(',')],
        tail: const <String>[],
      );
    }
    return (
      name: name,
      count: counted(node.buildKeys.length),
      scope: node.isProject
          ? <String>[node.project]
          : <String>['--targets', node.buildKeys.join(',')],
      tail: node.isProject ? const <String>['--all-targets'] : const <String>[],
    );
  }
}
