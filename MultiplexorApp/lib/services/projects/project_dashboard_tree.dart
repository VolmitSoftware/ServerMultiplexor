import 'dart:math' as math;

import 'project_dashboard_model.dart';

class ProjectDashboardNode {
  const ProjectDashboardNode({
    required this.project,
    required this.name,
    required this.targets,
    this.target,
    this.group,
    this.ancestors = const <String>[],
    this.ancestorLastChildren = const <bool>[],
    this.expanded = false,
    this.lastChild = false,
  });

  final String project;
  final String name;
  final List<ProjectDashboardRow> targets;
  final ProjectDashboardRow? target;
  final String? group;
  final List<String> ancestors;
  final List<bool> ancestorLastChildren;
  final bool expanded;
  final bool lastChild;

  bool get isBranch => target == null;
  bool get isProject => isBranch && group == null;
  int get depth => ancestors.length;
  String? get parentKey => ancestors.lastOrNull;
  String get key => target?.key ?? '$project:${group == null ? '' : '@$group'}';
  String get displayLabel {
    if (isProject) return name;
    if (isBranch) {
      return switch (group) {
        'fabric' => 'Fabric',
        'forge' => 'Forge',
        'neoforge' => 'NeoForge',
        _ => group!,
      };
    }
    if (depth == 0) return '$name / ${target!.target}';
    return group == null
        ? target!.target
        : target!.target.substring(group!.length + 1);
  }

  String treePrefix({required bool ascii}) {
    if (depth == 0) return '';
    return '${ancestorLastChildren.map((bool last) => last
            ? '   '
            : ascii
            ? '|  '
            : '│  ').join()}'
        '${lastChild
            ? ascii
                  ? '`- '
                  : '└─ '
            : ascii
            ? '|- '
            : '├─ '}';
  }

  /// A target's state, or for a branch the state that most needs attention
  /// among its targets: failures, then work in progress. A branch whose
  /// targets all finished reads `built 2/6` when only some ran Gradle.
  String get status {
    if (target != null) return target!.displayStatus;
    List<String> states = targets
        .map((ProjectDashboardRow row) => row.displayStatus)
        .toList(growable: false);
    for (String state in const <String>[
      'failed',
      'interrupted',
      'running',
      'delivering',
      'preparing',
      'paused',
      'queued',
      'blocked',
      'cancelled',
      'undelivered',
    ]) {
      if (states.contains(state)) return state;
    }
    if (states.toSet().length == 1) return states.first;
    if (!states.every(const <String>{'built', 'reused'}.contains)) {
      return 'partial';
    }
    return 'built '
        '${states.where((String state) => state == 'built').length}'
        '/${states.length}';
  }

  /// Whether any target here belongs to the current build rather than
  /// showing an older result.
  bool get current => targets.any((ProjectDashboardRow row) => row.current);

  /// A target's [ProjectDashboardRow.detail], or for a branch whose targets
  /// differ a count of each state.
  String get detail {
    if (target != null) return target!.detail;
    ProjectRunTally tally = ProjectRunTally.of(
      targets.map((ProjectDashboardRow row) => row.job),
    );
    return tally.states.contains(',') ? tally.states : '';
  }

  List<String> get buildKeys => targets
      .where((ProjectDashboardRow row) => row.registered)
      .map((ProjectDashboardRow row) => row.key)
      .toList(growable: false);

  String checkbox(Set<String> checked) {
    List<String> keys = buildKeys;
    if (keys.isEmpty) return ' - ';
    int count = keys.where(checked.contains).length;
    return count == 0
        ? '[ ]'
        : count == keys.length
        ? '[X]'
        : '[-]';
  }
}

List<ProjectDashboardNode> projectDashboardTree(
  List<ProjectDashboardRow> rows,
  Set<String> collapsed,
) {
  Map<String, List<ProjectDashboardRow>> projects =
      <String, List<ProjectDashboardRow>>{};
  for (ProjectDashboardRow row in rows) {
    projects.putIfAbsent(row.project, () => <ProjectDashboardRow>[]).add(row);
  }
  List<ProjectDashboardNode> nodes = <ProjectDashboardNode>[];
  for (MapEntry<String, List<ProjectDashboardRow>> entry in projects.entries) {
    if (entry.value.length == 1) {
      nodes.add(
        ProjectDashboardNode(
          project: entry.key,
          name: entry.value.single.name,
          targets: entry.value,
          target: entry.value.single,
        ),
      );
      continue;
    }
    String projectKey = '${entry.key}:';
    nodes.add(
      ProjectDashboardNode(
        project: entry.key,
        name: entry.value.first.name,
        targets: entry.value,
        expanded: !collapsed.contains(projectKey),
      ),
    );
    if (collapsed.contains(projectKey)) continue;
    Map<String, List<ProjectDashboardRow>> platforms =
        <String, List<ProjectDashboardRow>>{};
    for (ProjectDashboardRow row in entry.value) {
      String platform = row.target.split('-').first;
      if (<String>{'fabric', 'forge', 'neoforge'}.contains(platform) &&
          row.target.startsWith('$platform-')) {
        platforms.putIfAbsent(platform, () => <ProjectDashboardRow>[]).add(row);
      }
    }
    Set<String> emitted = <String>{};
    List<(String?, List<ProjectDashboardRow>)> children =
        <(String?, List<ProjectDashboardRow>)>[];
    for (ProjectDashboardRow row in entry.value) {
      String platform = row.target.split('-').first;
      List<ProjectDashboardRow>? siblings = platforms[platform];
      if (siblings != null && siblings.length > 1) {
        if (emitted.add(platform)) children.add((platform, siblings));
      } else {
        children.add((null, <ProjectDashboardRow>[row]));
      }
    }
    for (int index = 0; index < children.length; index++) {
      (String?, List<ProjectDashboardRow>) child = children[index];
      String? group = child.$1;
      bool last = index == children.length - 1;
      if (group == null) {
        nodes.add(
          ProjectDashboardNode(
            project: entry.key,
            name: child.$2.single.name,
            targets: child.$2,
            target: child.$2.single,
            ancestors: <String>[projectKey],
            lastChild: last,
          ),
        );
        continue;
      }
      String groupKey = '${entry.key}:@$group';
      nodes.add(
        ProjectDashboardNode(
          project: entry.key,
          name: entry.value.first.name,
          targets: child.$2,
          group: group,
          ancestors: <String>[projectKey],
          expanded: !collapsed.contains(groupKey),
          lastChild: last,
        ),
      );
      if (collapsed.contains(groupKey)) continue;
      for (ProjectDashboardRow row in child.$2) {
        nodes.add(
          ProjectDashboardNode(
            project: entry.key,
            name: row.name,
            targets: <ProjectDashboardRow>[row],
            target: row,
            group: group,
            ancestors: <String>[projectKey, groupKey],
            ancestorLastChildren: <bool>[last],
            lastChild: identical(row, child.$2.last),
          ),
        );
      }
    }
  }
  return nodes;
}

List<int> projectTreeViewport(
  List<ProjectDashboardNode> nodes,
  int selected,
  int capacity,
) {
  if (nodes.isEmpty || capacity <= 0) return <int>[];
  int start = math.max(0, selected - capacity + 1);
  List<int> parents = nodes[selected].ancestors
      .map(
        (String key) =>
            nodes.indexWhere((ProjectDashboardNode node) => node.key == key),
      )
      .where((int index) => index >= 0)
      .toList(growable: false);
  List<int> pinned = <int>[];
  while (true) {
    pinned = parents
        .where((int index) => index < start)
        .toList(growable: false);
    if (pinned.length >= capacity) {
      pinned = pinned.sublist(pinned.length - capacity + 1);
    }
    if (selected < start + capacity - pinned.length) break;
    start++;
  }
  return <int>[
    ...pinned,
    for (
      int index = start;
      index < math.min(nodes.length, start + capacity - pinned.length);
      index++
    )
      index,
  ];
}
