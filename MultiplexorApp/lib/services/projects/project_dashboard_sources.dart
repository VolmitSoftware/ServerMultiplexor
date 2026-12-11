import 'dart:async';
import 'dart:convert';

import 'package:path/path.dart' as p;

import '../../utils/user_prompt.dart';
import 'project_dashboard_model.dart';
import 'project_source.dart';

/// A project's saved source selection and, once Git has been asked, what it
/// resolves to now.
class ProjectDashboardSource {
  const ProjectDashboardSource(this.selection, [this.current]);

  final ProjectSource selection;

  /// Null until resolved; the working tree with a warning when [selection]
  /// is gone.
  final ProjectSource? current;

  String? get warning => current?.warning;

  /// What the project row shows after its name, such as `branch dev` or
  /// `worktree feature-x`; empty for the working tree.
  String get tag {
    if (selection.isWorkingTree) return '';
    String place = selection.kind == projectSourceWorktree
        ? 'worktree ${p.basename(selection.path!)}'
        : 'branch ${selection.name}';
    return projectText(warning == null ? place : '$place missing');
  }

  Object? toJson() => <Object?>[selection.toJson(), current?.toJson()];

  /// The resolved source in full, such as `branch dev 4f2c1a9e0`.
  String get label => projectText((current ?? selection).label);
}

/// Keeps the saved source selections in step with the store and resolves
/// each one through Git in the background: at once when it changes, then
/// every [interval]. Only projects with a selection other than the working
/// tree are resolved.
class ProjectSourceTracker {
  ProjectSourceTracker(
    this._selections,
    this._resolve, {
    this.interval = const Duration(seconds: 15),
  });

  final Map<String, ProjectSource> Function() _selections;
  final Future<ProjectSource> Function(String project)? _resolve;
  final Duration interval;
  final Map<String, (ProjectSource, ProjectSource)> _resolved =
      <String, (ProjectSource, ProjectSource)>{};
  final Map<String, DateTime> _asked = <String, DateTime>{};
  final Set<String> _pending = <String>{};

  /// Changes whenever a resolution lands, so callers can tell a redraw is due.
  int version = 0;

  Map<String, ProjectDashboardSource> poll(DateTime now) {
    Map<String, ProjectSource> saved = _selections();
    _resolved.removeWhere(
      (String project, (ProjectSource, ProjectSource) _) =>
          !saved.containsKey(project),
    );
    Map<String, ProjectDashboardSource> sources =
        <String, ProjectDashboardSource>{};
    for (MapEntry<String, ProjectSource> entry in saved.entries) {
      (ProjectSource, ProjectSource)? resolved = _resolved[entry.key];
      bool fresh = resolved != null && resolved.$1.sameSelection(entry.value);
      DateTime? asked = _asked[entry.key];
      if (_resolve != null &&
          !_pending.contains(entry.key) &&
          (!fresh || asked == null || now.difference(asked) >= interval)) {
        _pending.add(entry.key);
        _asked[entry.key] = now;
        unawaited(_ask(entry.key, entry.value));
      }
      sources[entry.key] = ProjectDashboardSource(
        entry.value,
        fresh ? resolved.$2 : null,
      );
    }
    return sources;
  }

  Future<void> _ask(String project, ProjectSource selection) async {
    try {
      ProjectSource current = await _resolve!(project);
      (ProjectSource, ProjectSource)? previous = _resolved[project];
      if (previous == null ||
          !previous.$1.sameSelection(selection) ||
          jsonEncode(previous.$2.toJson()) != jsonEncode(current.toJson())) {
        version++;
      }
      _resolved[project] = (selection, current);
    } catch (_) {
      // A project that left the catalog or a Git failure keeps the saved
      // selection on screen; the next poll asks again.
    } finally {
      _pending.remove(project);
    }
  }
}

/// One choice in the source picker.
typedef ProjectSourceChoice = ({ProjectSource source, bool selected});

/// The choices of a `projects sources --json` result, in its order: the
/// working tree, worktrees, local branches, then remote branches.
List<ProjectSourceChoice> projectSourceChoicesOf(
  Map<String, Object?> json,
) => <ProjectSourceChoice>[
  for (Map<String, Object?> item in projectMaps(json['sources']))
    (source: ProjectSource.fromJson(item), selected: item['selected'] == true),
];

/// The picker rows for [choices]; each selectable row's value is its index
/// in [choices], and Back is -1.
List<MenuEntry<int>> projectSourceEntries(List<ProjectSourceChoice> choices) {
  List<MenuEntry<int>> entries = <MenuEntry<int>>[];
  String? section;
  for (int index = 0; index < choices.length; index++) {
    ProjectSource source = choices[index].source;
    String heading = switch (source.kind) {
      projectSourceWorkingTree => '',
      projectSourceWorktree => 'Worktrees',
      _ => source.remote ? 'Remote branches' : 'Branches',
    };
    if (heading.isNotEmpty && heading != section) {
      entries.add(MenuEntry<int>.separator(heading));
    }
    section = heading;
    String commit = source.shortCommit ?? '';
    entries.add(
      MenuEntry<int>(
        source.isWorkingTree ? 'Working tree' : projectText(source.name),
        value: index,
        badge: choices[index].selected ? 'selected' : null,
        badgeColor: choices[index].selected ? Ui.theme.ok : null,
        detail: switch (source.kind) {
          projectSourceWorkingTree =>
            '${projectText(source.name)} $commit'.trim(),
          projectSourceWorktree => '${_shortPath(source.path!)} $commit'.trim(),
          _ => commit,
        },
      ),
    );
  }
  entries.add(const MenuEntry<int>('Back', value: -1, shortcut: 'q'));
  return entries;
}

/// The last two segments of [path], such as `.worktrees/feature-x`.
String _shortPath(String path) =>
    projectText(p.join(p.basename(p.dirname(path)), p.basename(path)));

/// The `projects source` command that saves [source] for [project].
List<String> projectSourceCommand(String project, ProjectSource source) =>
    <String>[
      'source',
      project,
      ...switch (source.kind) {
        projectSourceWorktree => <String>['--worktree', source.path!],
        projectSourceBranch => <String>['--branch', source.name],
        _ => const <String>['--working-tree'],
      },
      '--json',
    ];

/// The picker behind `g`: lists what [project] can build from and returns
/// the command that saves the choice, a footer notice, or null.
Future<List<String>?> projectSourcePrompt(
  Future<int> Function(
    List<String> arguments, {
    required void Function(String) output,
    required void Function(String) error,
  })
  command, {
  required String? project,
  required String? name,
}) async {
  if (project == null) {
    return const <String>['notice', 'Select a project to pick its source.'];
  }
  List<String> output = <String>[];
  List<String> errors = <String>[];
  int code = await Ui.spin(
    'Reading sources',
    () => command(
      <String>['sources', project, '--json'],
      output: output.add,
      error: errors.add,
    ),
  );
  Object? decoded;
  try {
    decoded = code == 0 ? jsonDecode(output.join('\n')) : null;
  } on FormatException {
    decoded = null;
  }
  if (decoded is! Map<String, Object?>) {
    String reason =
        errors.where((String line) => line.trim().isNotEmpty).lastOrNull ??
        'exit code $code';
    return <String>[
      'notice',
      'Sources of ${name ?? project} unavailable: ${projectText(reason)}',
    ];
  }
  List<ProjectSourceChoice> choices = projectSourceChoicesOf(decoded);
  List<MenuEntry<int>> entries = projectSourceEntries(choices);
  Object? current = decoded['current'];
  String? warning = current is Map<String, Object?>
      ? current['warning'] as String?
      : null;
  int chosen = await menuSelect<int>(
    '${name ?? project} source',
    entries,
    initialIndex: entries
        .indexWhere((MenuEntry<int> entry) => entry.badge != null)
        .clamp(0, entries.length - 1),
    footer: warning == null ? null : projectText(warning),
  );
  if (chosen < 0) return null;
  return projectSourceCommand(project, choices[chosen].source);
}
