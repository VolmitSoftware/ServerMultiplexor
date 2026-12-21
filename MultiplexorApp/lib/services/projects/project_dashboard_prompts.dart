import 'dart:convert';
import 'dart:io';

import '../../utils/user_prompt.dart';
import 'project_build_limits.dart';
import 'project_dashboard_model.dart';
import 'project_dashboard_sources.dart';
import 'project_dashboard_summary.dart';
import 'project_dashboard_tree.dart';
import 'project_destination_editor.dart';
import 'project_model.dart';
import 'project_remote.dart';
import 'project_terminal.dart';

enum ProjectDashboardAction {
  actions,
  build,
  scan,
  setup,
  history,
  retry,
  cancel,
  kill,
  deploy,
  logs,
  limits,
  locations,
  reuse,
  source,
}

typedef ProjectDashboardCommand =
    Future<int> Function(
      List<String> arguments, {
      required void Function(String) output,
      required void Function(String) error,
    });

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
    this.spaceEnabled = true,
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
  final bool spaceEnabled;

  /// The dashboard's remembered build switches.
  final ProjectBuildOptions? options;

  String? get project => node?.project ?? row?.project;
  String? get projectName => node?.name ?? row?.name;
  bool get registered =>
      node == null ? row?.registered ?? false : node!.buildKeys.isNotEmpty;
}

/// The prompts behind the dashboard's actions. Each returns the projects
/// command to run, `['view', runId]` to show a run (empty for the latest
/// results), `['notice', text]` for a footer message, or null.
class ProjectDashboardPrompts {
  ProjectDashboardPrompts(this.command, {this.remote, this.terminal});

  final ProjectDashboardCommand command;
  final ProjectRemote? remote;

  /// Where the full-screen Locations editor draws; the process terminal when
  /// null.
  final ProjectTerminal? terminal;
  final ProjectBuildOptions _fallback = ProjectBuildOptions();

  ProjectBuildOptions _options(ProjectDashboardSelection selection) =>
      selection.options ?? _fallback;

  Future<List<String>?> request(
    ProjectDashboardAction action,
    ProjectDashboardSelection selection,
  ) async {
    switch (action) {
      case ProjectDashboardAction.actions:
        return _actions(selection);
      case ProjectDashboardAction.build:
        return _build(selection);
      case ProjectDashboardAction.limits:
        return _limits(selection.limits);
      case ProjectDashboardAction.locations:
        return _locations(selection);
      case ProjectDashboardAction.scan:
        return _scan(selection);
      case ProjectDashboardAction.setup:
        return _setup();
      case ProjectDashboardAction.history:
        return _history(selection);
      case ProjectDashboardAction.retry:
        return _retry(selection);
      case ProjectDashboardAction.cancel:
        return _cancel(selection);
      case ProjectDashboardAction.kill:
        return _kill(selection);
      case ProjectDashboardAction.deploy:
        return _deploy(selection);
      case ProjectDashboardAction.logs:
        return _logs(selection);
      case ProjectDashboardAction.source:
        return projectSourcePrompt(
          command,
          project: selection.registered ? selection.project : null,
          name: selection.projectName,
        );
      case ProjectDashboardAction.reuse:
        ProjectBuildOptions options = _options(selection);
        options.reuse = !options.reuse;
        return <String>['notice', _reuseDetail(options)];
    }
  }

  Future<List<String>?> _actions(ProjectDashboardSelection selection) async {
    Map<String, Object?>? active = _activeRun(selection);
    List<MenuEntry<String>> entries = <MenuEntry<String>>[
      if (selection.catalog.isNotEmpty)
        MenuEntry<String>(
          selection.checkedTargets.isNotEmpty
              ? 'Build ${selection.checkedTargets.length} checked ${selection.checkedTargets.length == 1 ? 'target' : 'targets'}'
              : 'Build targets',
          value: 'build',
          shortcut: 'b',
        ),
      const MenuEntry<String>(
        'Scan source folder',
        value: 'scan',
        shortcut: 's',
      ),
      const MenuEntry<String>(
        'Convert Gradle project',
        value: 'setup',
        shortcut: 'i',
        detail: 'Add build targets',
      ),
      MenuEntry<String>(
        'Reuse unchanged builds',
        value: 'reuse',
        detail: _options(selection).reuse ? 'On' : 'Off',
        shortcut: 'u',
      ),
      MenuEntry<String>(
        'Build limits',
        value: 'limits',
        detail: _limitsDetail(selection.limits),
        shortcut: 'p',
      ),
      if (selection.registered)
        MenuEntry<String>(
          '${selection.projectName} source',
          value: 'source',
          shortcut: 'g',
        ),
      const MenuEntry<String>(
        'Manage destinations',
        value: 'locations',
        shortcut: 'o',
      ),
      if (selection.runs.isNotEmpty)
        const MenuEntry<String>('Run history', value: 'history', shortcut: 'h'),
      if (selection.row?.logPath.isNotEmpty ?? false)
        const MenuEntry<String>(
          'Show complete target log',
          value: 'logs',
          shortcut: 'l',
        ),
      if (selection.rows.any(
        (ProjectDashboardRow row) =>
            projectUnfinishedStates.contains(row.status),
      ))
        const MenuEntry<String>(
          'Rebuild failed targets',
          value: 'retry',
          shortcut: 'r',
        ),
      if (selection.rows.any(
        (ProjectDashboardRow row) => row.status == 'succeeded',
      ))
        const MenuEntry<String>('Deliver jars', value: 'deploy', shortcut: 'd'),
      if (active != null)
        MenuEntry<String>(
          'Cancel running build',
          value: 'cancel',
          shortcut: 'c',
          labelColor: Ui.theme.danger,
        ),
      if (active != null)
        MenuEntry<String>(
          'Kill build and trash its files',
          value: 'kill',
          shortcut: 'k',
          labelColor: Ui.theme.danger,
        ),
      const MenuEntry<String>('Back', value: 'back', shortcut: 'q'),
    ];
    while (true) {
      String selected = await menuSelect<String>('Project actions', entries);
      if (selected == 'back') return null;
      try {
        List<String>? result = await request(
          ProjectDashboardAction.values.byName(selected),
          selection,
        );
        if (result != null) return result;
      } on PromptBackNavigation {
        continue;
      }
    }
  }

  String _limitsDetail(ProjectBuildLimits limits) => [
    if (limits.mode == ProjectMode.quiet) 'Quiet',
    if (limits.mode == ProjectMode.hold) 'On hold',
    if (limits.auto) 'Automatic',
    if (limits.hasCeilings)
      '${limits.jobsLabel} / ${limits.memoryMiB} MiB / ${limits.workersLabel}',
  ].join(' · ');

  String _reuseDetail(ProjectBuildOptions options) => options.reuse
      ? 'On: a target with unchanged sources skips Gradle and delivers its last jar'
      : 'Off: Gradle runs for every target';

  List<String> _buildCommand(
    ProjectDashboardSelection selection,
    List<String> scope, {
    List<String> tail = const <String>[],
  }) {
    ProjectBuildOptions options = _options(selection);
    return <String>[
      'build',
      ...scope,
      if (options.reuse) '--changed',
      '--packaging',
      options.packaging,
      ...tail,
      if (!selection.limits.auto) ...<String>[
        '--jobs',
        '${selection.limits.jobs}',
        '--memory',
        '${selection.limits.memoryMiB}',
        '--workers',
        '${selection.limits.workers}',
      ],
    ];
  }

  /// Names and filters of the destinations that pick targets, such as
  /// `dropins (plugin 26.3)`.
  String _filtersText(List<Map<String, Object?>> destinations) => destinations
      .where(projectDestinationFilters)
      .map(
        (Map<String, Object?> destination) =>
            '${projectText(destination['name'])} '
            '(${<Object?>[destination['platform'], destination['minecraft']].whereType<String>().join(' ')})',
      )
      .join(', ');

  Future<List<String>?> _build(ProjectDashboardSelection selection) async {
    if (selection.catalog.isEmpty) return _scan(selection);
    ProjectBuildOptions options = _options(selection);
    ProjectDashboardRow? row = selection.row;
    List<String> every = projectDashboardRows(
      selection.catalog,
      null,
    ).map((ProjectDashboardRow target) => target.key).toList();
    List<String> project = selection.registered
        ? every
              .where((String key) => key.startsWith('${selection.project}:'))
              .toList()
        : <String>[];
    List<String> mine(List<String> keys) => projectTargetsForDestinations(
      selection.catalog,
      keys,
      selection.destinations,
    );
    List<String> checkedMine = mine(selection.checkedTargets);
    List<String> projectMine = mine(project);
    List<String> everyMine = mine(every);
    String filters = _filtersText(selection.destinations);
    String detail(List<String> keys) =>
        '${projectTargetsText(keys, selection.catalog)} / for $filters';
    while (true) {
      String scope = await menuSelect<String>('Build', <MenuEntry<String>>[
        if (selection.checkedTargets.isNotEmpty) ...<MenuEntry<String>>[
          if (checkedMine.isNotEmpty)
            MenuEntry<String>(
              'Checked targets my destinations take '
              '(${checkedMine.length} of ${selection.checkedTargets.length})',
              value: 'checked-mine',
              detail: detail(checkedMine),
            ),
          MenuEntry<String>(
            'Build ${selection.checkedTargets.length} checked ${selection.checkedTargets.length == 1 ? 'target' : 'targets'}',
            value: 'checked',
            detail: selection.checkedTargets.join(', '),
          ),
        ],
        if (row != null && row.registered)
          MenuEntry<String>('${row.name} ${row.target}', value: 'target'),
        if (project.isNotEmpty) ...<MenuEntry<String>>[
          if (projectMine.isNotEmpty)
            MenuEntry<String>(
              '${selection.projectName}, targets my destinations take '
              '(${projectMine.length} of ${project.length})',
              value: 'project-mine',
              detail: detail(projectMine),
            ),
          MenuEntry<String>(
            '${selection.projectName}, all ${project.length} targets',
            value: 'project',
          ),
        ],
        if (everyMine.isNotEmpty)
          MenuEntry<String>(
            'Every target my destinations take '
            '(${everyMine.length} of ${every.length})',
            value: 'every-mine',
            detail: detail(everyMine),
          ),
        MenuEntry<String>(
          'Everything, all ${every.length} targets',
          value: 'all',
        ),
        MenuEntry<String>(
          'Reuse unchanged builds',
          value: 'reuse',
          detail: _reuseDetail(options),
        ),
        MenuEntry<String>(
          'Packaging',
          value: 'packaging',
          detail: options.packaging == 'local'
              ? 'Local: full checks, fast compression'
              : 'Compact: full checks, maximum compression',
        ),
        MenuEntry<String>(
          'Change build limits',
          value: 'limits',
          detail: _limitsDetail(selection.limits),
        ),
        const MenuEntry<String>('Back', value: 'back', shortcut: 'q'),
      ]);
      switch (scope) {
        case 'back':
          return null;
        case 'reuse':
          options.reuse = !options.reuse;
        case 'packaging':
          options.packaging = options.packaging == 'local'
              ? 'compact'
              : 'local';
        case 'limits':
          try {
            List<String>? result = await _limits(selection.limits);
            if (result != null) return result;
          } on PromptBackNavigation {
            continue;
          }
        case 'checked-mine':
          return _buildCommand(selection, <String>[
            '--targets',
            checkedMine.join(','),
          ]);
        case 'checked':
          return _buildCommand(selection, <String>[
            '--targets',
            selection.checkedTargets.join(','),
          ]);
        case 'target':
          return _buildCommand(
            selection,
            <String>[selection.project!],
            tail: <String>['--target', row!.target],
          );
        case 'project-mine':
          return _buildCommand(selection, <String>[
            '--targets',
            projectMine.join(','),
          ]);
        case 'project':
          return _buildCommand(
            selection,
            <String>[selection.project!],
            tail: const <String>['--all-targets'],
          );
        case 'every-mine':
          return _buildCommand(selection, <String>[
            '--targets',
            everyMine.join(','),
          ]);
        default:
          return _buildCommand(selection, <String>[
            '--targets',
            every.join(','),
          ]);
      }
    }
  }

  /// Rebuilds the targets whose latest result failed: the engine's retry
  /// when they are exactly one run's unfinished targets, otherwise a build of
  /// those targets, so targets a newer run fixed are left alone.
  List<String> _retry(ProjectDashboardSelection selection) {
    String? pinned = selection.pinned
        ? (selection.run?['id'] as String?)
        : null;
    if (pinned != null) return <String>['retry', pinned];
    List<ProjectDashboardRow> failed = selection.rows
        .where(
          (ProjectDashboardRow row) =>
              row.registered && projectUnfinishedStates.contains(row.status),
        )
        .toList();
    if (failed.isEmpty) {
      return const <String>['notice', 'No failed targets to rebuild.'];
    }
    Set<String> keys = failed.map((ProjectDashboardRow row) => row.key).toSet();
    Set<String?> runs = failed
        .map((ProjectDashboardRow row) => row.runId)
        .toSet();
    if (runs.length == 1 && runs.single != null) {
      Map<String, Object?>? run = selection.runs
          .where((Map<String, Object?> item) => item['id'] == runs.single)
          .firstOrNull;
      Set<String> unfinished = <String>{
        for (Map<String, Object?> job in projectMaps(run?['jobs']))
          if (projectUnfinishedStates.contains(job['status']))
            projectText(job['key']),
      };
      if (unfinished.length == keys.length && unfinished.containsAll(keys)) {
        return <String>['retry', runs.single!];
      }
    }
    return _buildCommand(selection, <String>['--targets', keys.join(',')]);
  }

  Map<String, Object?>? _activeRun(ProjectDashboardSelection selection) {
    if (selection.pinned) {
      return <String>{
            'queued',
            'preparing',
            'running',
          }.contains(selection.run?['status'])
          ? selection.run
          : null;
    }
    return selection.runs
            .where(
              (Map<String, Object?> run) =>
                  run['status'] == 'running' || run['status'] == 'preparing',
            )
            .firstOrNull ??
        selection.runs
            .where((Map<String, Object?> run) => run['status'] == 'queued')
            .firstOrNull;
  }

  Future<List<String>?> _cancel(ProjectDashboardSelection selection) async {
    Map<String, Object?>? run = _activeRun(selection);
    if (run == null) return const <String>['notice', 'No build is running.'];
    Ui.contextLine(
      Ui.theme.paint(
        'Cancel ${projectRunLabel(run, DateTime.now())}',
        Ui.theme.danger,
      ),
    );
    if (!await Ui.confirm('Stop its active and queued targets?')) return null;
    return <String>['cancel', projectText(run['id'])];
  }

  Future<List<String>?> _kill(ProjectDashboardSelection selection) async {
    Map<String, Object?>? run = _activeRun(selection);
    if (run == null) return const <String>['notice', 'No build is running.'];
    Ui.contextLine(
      Ui.theme.paint(
        'Kill ${projectRunLabel(run, DateTime.now())}',
        Ui.theme.danger,
      ),
    );
    if (!await Ui.confirm(
      'Kill it now and delete its logs and scratch files?',
    )) {
      return null;
    }
    return <String>['kill', projectText(run['id'])];
  }

  Future<List<String>?> _logs(ProjectDashboardSelection selection) async {
    ProjectDashboardRow? row = selection.row;
    String? run = selection.pinned
        ? (selection.run?['id'] as String?)
        : row?.runId;
    if (row == null) {
      return const <String>['notice', 'Select a target to see its log.'];
    }
    if (run == null || row.logPath.isEmpty) {
      return <String>['notice', '${row.name} ${row.target} has no build log.'];
    }
    for (final detail in row.allocationDetails) {
      stdout.writeln(projectText(detail));
    }
    await command(
      <String>['logs', run, '--target', row.key],
      output: (String line) => stdout.writeln(projectOutputText(line)),
      error: (String line) =>
          stdout.writeln(Ui.theme.paint(projectText(line), Ui.theme.danger)),
    );
    await Ui.pause();
    return null;
  }

  Future<List<String>?> _limits(ProjectBuildLimits limits) async {
    Map<String, int> values = <String, int>{
      'jobs': limits.jobs,
      'memory': limits.memoryMiB,
      'workers': limits.workers,
    };
    Map<String, String> labels = <String, String>{
      'jobs': 'Parallel builds',
      'memory': 'Total memory budget (MiB)',
      'workers': 'Total Gradle workers',
    };
    while (true) {
      String setting =
          await menuSelect<String>('Build limits', <MenuEntry<String>>[
            for (String key in values.keys)
              MenuEntry<String>(
                labels[key]!,
                value: key,
                detail: '${values[key]}',
              ),
            const MenuEntry<String>('Save numeric limits', value: 'save'),
            const MenuEntry<String>('Back', value: 'back', shortcut: 'q'),
            const MenuEntry<String>(
              'Automatic · use available resources',
              value: 'auto',
              shortcut: 'a',
            ),
            const MenuEntry<String>(
              'Quiet · one worker',
              value: 'quiet',
              shortcut: 'w',
            ),
            const MenuEntry<String>(
              'Hold new builds',
              value: 'hold',
              shortcut: 'h',
            ),
            if (limits.mode != ProjectMode.auto)
              const MenuEntry<String>(
                'Resume normal scheduling',
                value: 'resume',
                shortcut: 'r',
              ),
          ], footer: 'Current policy · ${_limitsDetail(limits)}');
      if (setting == 'auto') return const ['limits', '--auto'];
      if (setting == 'quiet' || setting == 'hold' || setting == 'resume') {
        return ['limits', '--mode', setting == 'resume' ? 'auto' : setting];
      }
      if (setting == 'back') return null;
      if (setting == 'save') {
        return <String>[
          'limits',
          for (MapEntry<String, int> value in values.entries) ...<String>[
            '--${value.key}',
            '${value.value}',
          ],
        ];
      }
      try {
        values[setting] = int.parse(
          await Ui.input(
            labels[setting]!,
            defaultValue: '${values[setting]}',
            validator: (String value) => (int.tryParse(value) ?? 0) > 0,
            validationMessage: 'Enter a positive integer.',
          ),
        );
      } on PromptBackNavigation {
        continue;
      }
    }
  }

  Future<List<String>> _scan(ProjectDashboardSelection selection) async =>
      <String>[
        'scan',
        await Ui.input(
          'Source folder',
          defaultValue: selection.catalog.isEmpty
              ? Directory.current.path
              : projectText(selection.catalog.first['sourceRoot']),
          validator: (String value) => value.isNotEmpty,
        ),
      ];

  Future<List<String>?> _setup() async {
    Ui.appHeader('CONVERT GRADLE PROJECT', const []);
    Ui.contextLine(
      'Choose the project root containing gradlew and build.gradle or build.gradle.kts.',
    );
    Ui.contextLine(
      'Review detected targets and file changes, then confirm to write them and scan the project.',
    );
    String path = await Ui.input(
      'Project root folder',
      validator: (String value) => value.trim().isNotEmpty,
    );
    List<String> output = <String>[];
    List<String> errors = <String>[];
    List<String> arguments = <String>['init', path, '--json'];
    int code = await command(arguments, output: output.add, error: errors.add);
    if (code != 0) {
      for (String error in errors) {
        Ui.contextLine(Ui.theme.paint(projectText(error), Ui.theme.danger));
      }
      await Ui.pause();
      return null;
    }
    Object? decoded = jsonDecode(output.join('\n'));
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('Invalid project setup preview');
    }
    Ui.appHeader('CONVERSION PREVIEW', const []);
    Ui.contextLine(projectText(decoded['path']));
    for (Map<String, Object?> target in projectMaps(decoded['targets'])) {
      Ui.contextLine(
        '${projectText(target['id'])}: '
        '${projectText(target['platform'] ?? 'library')} '
        '(${projectText(target['projectDirectory'])})',
      );
    }
    for (Map<String, Object?> file in projectMaps(decoded['files'])) {
      Ui.contextLine(
        '\n${projectText(file['action'])}: ${projectText(file['path'])}',
      );
      Ui.contextLine(projectOutputText(file['content']?.toString() ?? ''));
    }
    for (Object? warning
        in decoded['warnings'] as List<Object?>? ?? <Object?>[]) {
      Ui.contextLine(Ui.theme.paint(projectText(warning), Ui.theme.warn));
    }
    if (!await Ui.confirm('Write this configuration and scan the project?')) {
      return null;
    }
    output.clear();
    errors.clear();
    code = await command(
      <String>[...arguments, '--apply'],
      output: output.add,
      error: errors.add,
    );
    if (code != 0) {
      for (String error in errors) {
        Ui.contextLine(Ui.theme.paint(projectText(error), Ui.theme.danger));
      }
      await Ui.pause();
      return null;
    }
    return <String>['scan', path];
  }

  Future<List<String>?> _history(ProjectDashboardSelection selection) async {
    if (selection.runs.isEmpty) {
      return const <String>['notice', 'No build runs yet.'];
    }
    DateTime now = DateTime.now();
    String id = await menuSelect<String>('Build runs', <MenuEntry<String>>[
      if (selection.pinned)
        const MenuEntry<String>(
          'Latest results',
          value: 'latest',
          detail: "Each target's newest result",
        ),
      for (Map<String, Object?> run in selection.runs)
        MenuEntry<String>(
          projectRunLabel(run, now),
          value: projectText(run['id']),
          detail: <String>[
            projectRunStatus(run),
            projectRunTiming(run, now),
            projectRunSources(run),
          ].where((String part) => part.isNotEmpty).join(' / '),
        ),
      const MenuEntry<String>('Back', value: 'back', shortcut: 'q'),
    ]);
    return switch (id) {
      'back' => null,
      'latest' => const <String>['view', ''],
      _ => <String>['view', id],
    };
  }

  String _destinationDetail(Map<String, Object?> destination) {
    String kind = switch (destination['kind']) {
      'directory' => 'Folder ${projectText(destination['path'])}',
      'instance' => 'Instance ${projectText(destination['instance'])}',
      'dropins' => 'Shared dropins',
      'remote' =>
        'Remote ${projectText(destination['serverName'] ?? destination['server'])}'
            ' /${projectText(destination['directory'])}',
      _ => projectText(destination['kind']),
    };
    String filter = <Object?>[
      destination['platform'],
      destination['minecraft'],
    ].whereType<String>().join(' ');
    return '$kind / ${filter.isEmpty ? 'any jar' : filter}'
        '${destination['auto'] == false ? ' / auto off' : ''}';
  }

  Future<List<String>?> _locations(
    ProjectDashboardSelection selection, {
    bool newDestination = false,
  }) async {
    ProjectRemote? remote = this.remote;
    List<ProjectRemoteConnection> connections =
        const <ProjectRemoteConnection>[];
    String? activeConnection;
    String? connectionsError;
    try {
      connections = remote?.connections() ?? connections;
      activeConnection = remote?.activeConnection();
    } catch (error) {
      // A damaged profile file must not lock out local destinations.
      connections = const <ProjectRemoteConnection>[];
      connectionsError =
          'Remote connections unavailable: ${projectRemoteFailure(error)}';
    }
    ProjectDestinationEditor editor = ProjectDestinationEditor(
      spaceEnabled: selection.spaceEnabled,
      destinations: selection.destinations,
      canDeliver: selection.rows.any(
        (ProjectDashboardRow row) => row.deliverable,
      ),
      newDestination: newDestination,
      terminal: terminal,
      theme: Ui.theme,
      connections: connections,
      activeConnection: activeConnection,
      connectionsError: connectionsError,
      pickServer: remote == null ? null : _pickServer,
    );
    while (true) {
      ProjectDestinationEdit? edit = await editor.run();
      if (edit == null) return null;
      if (edit.action != ProjectDestinationEditAction.deliver) {
        return edit.arguments;
      }
      try {
        List<String>? result = await _deploy(
          selection,
          destination: edit.destination,
        );
        if (result != null) return result;
      } on PromptBackNavigation {
        continue;
      }
    }
  }

  /// Picks a connection when there are several, then one of its servers.
  Future<ProjectRemotePick?> _pickServer(String? connection) async {
    ProjectRemote remote = this.remote!;
    List<ProjectRemoteConnection> connections = remote.connections();
    String? chosen = connection ?? remote.activeConnection();
    if (connections.length > 1) {
      chosen = await menuSelect<String>(
        'Remote connection',
        <MenuEntry<String>>[
          for (ProjectRemoteConnection item in connections)
            MenuEntry<String>(item.name, value: item.id, detail: item.id),
          const MenuEntry<String>('Back', value: '', shortcut: 'q'),
        ],
        initialIndex: connections
            .indexWhere((ProjectRemoteConnection item) => item.id == chosen)
            .clamp(0, connections.length),
      );
      if (chosen.isEmpty) return null;
    }
    if (chosen == null) return null;
    String panel = chosen;
    List<ProjectRemoteServer> servers = await Ui.spin(
      'Listing servers',
      () => remote.servers(panel),
    );
    if (servers.isEmpty) {
      throw StateError('The panel lists no servers for $panel');
    }
    String identifier =
        await menuSelect<String>('Upload to which server?', <MenuEntry<String>>[
          for (ProjectRemoteServer server in servers)
            MenuEntry<String>(
              server.name,
              value: server.identifier,
              detail: server.identifier,
            ),
          const MenuEntry<String>('Back', value: '', shortcut: 'q'),
        ]);
    ProjectRemoteServer? server = servers
        .where((ProjectRemoteServer item) => item.identifier == identifier)
        .firstOrNull;
    return server == null
        ? null
        : ProjectRemotePick(connection: panel, server: server);
  }

  /// What `d` delivers: the checked targets, else the focused target or
  /// branch, else every target; only those with jars to deliver.
  (String, List<String>) _deliveryScope(ProjectDashboardSelection selection) {
    List<ProjectDashboardRow> scope = selection.checkedTargets.isNotEmpty
        ? selection.rows
              .where(
                (ProjectDashboardRow row) =>
                    selection.checkedTargets.contains(row.key),
              )
              .toList()
        : selection.node?.targets ??
              (selection.row == null
                  ? selection.rows
                  : <ProjectDashboardRow>[selection.row!]);
    String label = selection.checkedTargets.isNotEmpty
        ? projectTargetsText(selection.checkedTargets, selection.catalog)
        : selection.node?.isBranch ?? false
        ? selection.node!.isProject
              ? selection.node!.name
              : '${selection.node!.name} ${selection.node!.displayLabel}'
        : selection.row != null
        ? '${selection.row!.name} ${selection.row!.target}'
        : 'any target';
    return (
      label,
      <String>[
        for (ProjectDashboardRow row in scope)
          if (row.registered && row.deliverable) row.key,
      ],
    );
  }

  Future<List<String>?> _deploy(
    ProjectDashboardSelection selection, {
    Map<String, Object?>? destination,
  }) async {
    (String, List<String>) scope = _deliveryScope(selection);
    if (scope.$2.isEmpty) {
      return <String>[
        'notice',
        'Nothing built to deliver for ${scope.$1}. Build it with b first.',
      ];
    }
    String? run = selection.pinned ? (selection.run?['id'] as String?) : null;
    if (destination == null) {
      while (true) {
        int chosen = await menuSelect<int>(
          'Deliver ${projectTargetsText(scope.$2, selection.catalog)} to',
          <MenuEntry<int>>[
            for (int index = 0; index < selection.destinations.length; index++)
              MenuEntry<int>(
                projectText(selection.destinations[index]['name']),
                value: index,
                detail: _destinationDetail(selection.destinations[index]),
              ),
            const MenuEntry<int>('Add destination', value: -1, shortcut: 'a'),
            const MenuEntry<int>('Back', value: -2, shortcut: 'q'),
          ],
        );
        if (chosen == -2) return null;
        if (chosen >= 0) {
          destination = selection.destinations[chosen];
          break;
        }
        try {
          return await _locations(selection, newDestination: true);
        } on PromptBackNavigation {
          continue;
        }
      }
    }
    String name = projectText(destination['name']);
    List<String> arguments = <String>[
      'deploy',
      ?run,
      '--to',
      name,
      '--targets',
      scope.$2.join(','),
    ];
    List<String> output = <String>[];
    List<String> errors = <String>[];
    int code = await command(
      <String>[...arguments, '--preview', '--json'],
      output: output.add,
      error: errors.add,
    );
    Map<String, Object?>? preview;
    if (code == 0) {
      Object? decoded = jsonDecode(output.join('\n'));
      if (decoded is Map<String, Object?>) preview = decoded;
    }
    if (preview == null) {
      String reason =
          errors.where((String line) => line.trim().isNotEmpty).lastOrNull ??
          'the preview failed';
      return <String>['notice', 'Cannot deliver to $name: $reason'];
    }
    List<Map<String, Object?>> actions = projectMaps(preview['actions']);
    _printPreview(name, destination, preview, actions, selection.catalog);
    String files = projectFilesText(<String>[
      for (Map<String, Object?> action in actions)
        if (action['action'] != 'remove') projectText(action['file']),
    ]);
    return await Ui.confirm('Deliver $files to $name?') ? arguments : null;
  }

  void _printPreview(
    String name,
    Map<String, Object?> destination,
    Map<String, Object?> preview,
    List<Map<String, Object?>> actions,
    List<Map<String, Object?>> catalog,
  ) {
    bool remote = preview['kind'] == 'remote';
    Ui.contextLine(
      Ui.theme.paint(
        remote
            ? 'UPLOAD TO ${projectText(preview['server'])} ${projectText(preview['directory'])}'
            : 'DELIVER TO ${name.toUpperCase()}  ${projectText(preview['path'])}',
        Ui.theme.bold,
      ),
    );
    for (Map<String, Object?> action in actions) {
      String owner = action['project'] == null
          ? ''
          : '  ${projectTargetsText(<String>['${action['project']}:${action['target']}'], catalog)}'
                '${projectSourceText(action['source']).isEmpty ? '' : ' / ${projectSourceText(action['source'])}'}';
      Ui.contextLine(
        '  ${projectText(action['action']).padRight(8)} '
        '${projectText(action['file'])}$owner',
      );
    }
    List<Map<String, Object?>> skipped = projectMaps(preview['skipped']);
    for (Map<String, Object?> item in skipped.take(5)) {
      Ui.contextLine(
        Ui.theme.paint(
          '  skip     ${projectTargetsText(<String>[projectText(item['target'])], catalog)}'
          ' (not for this destination)',
          Ui.theme.muted,
        ),
      );
    }
    if (skipped.length > 5) {
      Ui.contextLine(
        Ui.theme.paint('  and ${skipped.length - 5} more', Ui.theme.muted),
      );
    }
    if (remote) {
      Ui.contextLine(
        Ui.theme.paint(
          'Older copies of the same plugins are replaced'
          '${destination['restart'] == true ? '; a running server restarts' : ''}.',
          Ui.theme.muted,
        ),
      );
    }
  }
}
