import 'package:path/path.dart' as p;

import '../../utils/duration_format.dart';
import 'project_source.dart';

List<Map<String, Object?>> projectMaps(Object? value) => value is List
    ? value.whereType<Map<String, Object?>>().toList(growable: false)
    : const <Map<String, Object?>>[];

String projectText(Object? value) => (value?.toString() ?? '')
    .replaceAll(RegExp(r'\x1B\[[0-?]*[ -/]*[@-~]'), '')
    .replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]'), '');

String projectOutputText(String value) =>
    value.split('\n').map(projectText).join('\n');

/// Delivered [files] counted by kind, such as `2 jars` or
/// `1 jar and 3 resource packs`.
String projectFilesText(Iterable<String> files) {
  int packs = files
      .where((String file) => file.toLowerCase().endsWith('.zip'))
      .length;
  int jars = files.length - packs;
  return <String>[
    if (jars > 0 || packs == 0) jars == 1 ? '1 jar' : '$jars jars',
    if (packs > 0) packs == 1 ? '1 resource pack' : '$packs resource packs',
  ].join(' and ');
}

String projectRunTiming(Map<String, Object?> run, DateTime now) {
  DateTime? started =
      DateTime.tryParse(projectText(run['createdAt'])) ??
      DateTime.tryParse(projectText(run['startedAt']));
  DateTime? finished = DateTime.tryParse(projectText(run['finishedAt']));
  String status = projectText(run['status']);
  bool active = finished == null && _activeStates.contains(status);
  DateTime? ended =
      finished ??
      (active
          ? now
          : status == 'interrupted'
          ? DateTime.tryParse(projectText(run['heartbeatAt']))
          : null);
  String duration = started == null || ended == null
      ? '-'
      : formatCompactDuration(ended.difference(started));
  return '${active ? 'Elapsed' : 'Total'} $duration';
}

/// How long ago [then] was, in the largest whole unit.
String projectAge(DateTime then, DateTime now) {
  Duration age = now.difference(then);
  if (age.inMinutes < 1) return 'just now';
  if (age.inHours < 1) return '${age.inMinutes}m ago';
  if (age.inDays < 1) return '${age.inHours}h ago';
  return '${age.inDays}d ago';
}

/// The source a job, run or kept jar was built from, such as
/// `branch dev 4f2c1a9e0` or `worktree feature-x 4f2c1a9e0`; empty for the
/// working tree.
String projectSourceText(Object? json) {
  if (json is! Map<String, Object?>) return '';
  ProjectSource source;
  try {
    source = ProjectSource.fromJson(json);
  } on FormatException {
    return '';
  }
  if (source.isWorkingTree) {
    return source.warning == null ? '' : 'working tree (fallback)';
  }
  return <String>[
    source.kind == projectSourceWorktree
        ? 'worktree ${p.basename(source.path!)}'
        : 'branch ${source.name}',
    ?source.shortCommit,
  ].map(projectText).join(' ');
}

/// The projects of [run] built from somewhere other than their working
/// tree, such as `Adapt branch dev 4f2c1a9e0`.
String projectRunSources(Map<String, Object?> run) {
  Map<String, String> names = <String, String>{
    for (Map<String, Object?> project in projectMaps(run['projects']))
      projectText(project['id']): projectText(project['name'] ?? project['id']),
  };
  Object? recorded = run['sources'];
  Map<String, Object?> sources = recorded is Map<String, Object?>
      ? recorded
      : <String, Object?>{
          for (Map<String, Object?> job in projectMaps(run['jobs']))
            projectText(job['project']): job['source'],
        };
  return <String>[
    for (MapEntry<String, Object?> entry in sources.entries)
      if (projectSourceText(entry.value) case String text when text.isNotEmpty)
        '${names[entry.key] ?? projectText(entry.key)} $text',
  ].join(', ');
}

/// What a job did, in the dashboard's words. A good build reads `built` when
/// Gradle ran, `reused` when its last jars were served instead, and
/// `undelivered` when a destination refused them; it never reads `succeeded`.
String projectJobState(Map<String, Object?> job) {
  if (job['deliveryStatus'] == 'running') return 'delivering';
  String status = projectText(job['status']);
  if (status.isEmpty) return 'not built';
  if (status == 'running' && job['paused'] == true) return 'paused';
  if (status != 'succeeded') return status;
  if ((job['deliveryWarning'] ?? job['deliveryError']) != null) {
    return 'undelivered';
  }
  return job['reusedFrom'] != null ? 'reused' : 'built';
}

/// Where a finished job's jars went, read from its recorded deliveries.
class ProjectDelivery {
  ProjectDelivery._(this.delivered, this.failure, this.overwroteEdited);

  factory ProjectDelivery.of(Map<String, Object?> job) => ProjectDelivery._(
    <String>[
      for (Map<String, Object?> delivery in projectMaps(job['deliveries']))
        if (delivery['status'] == 'succeeded' &&
            projectMaps(delivery['actions']).any(
              (Map<String, Object?> action) => action['action'] != 'remove',
            ))
          projectText(delivery['destination']),
    ],
    projectText(job['deliveryWarning'] ?? job['deliveryError']),
    projectMaps(job['deliveries']).any(
      (Map<String, Object?> delivery) => projectMaps(
        delivery['actions'],
      ).any((Map<String, Object?> action) => action['edited'] == true),
    ),
  );

  /// Destinations the jars were copied to.
  final List<String> delivered;

  /// Why a delivery failed; runs recorded before delivery warnings named it
  /// deliveryError.
  final String failure;

  /// A jar edited by hand at a destination was replaced.
  final bool overwroteEdited;

  String get text => failure.isNotEmpty
      ? failure
      : delivered.isEmpty
      ? 'not delivered: no destination takes it'
      : 'delivered to ${delivered.join(', ')}'
            '${overwroteEdited ? ', replaced an edited jar' : ''}';
}

/// Counts of what a set of jobs did and where their jars went.
class ProjectRunTally {
  ProjectRunTally.of(Iterable<Map<String, Object?>> jobs) {
    for (Map<String, Object?> job in jobs) {
      total++;
      String state = projectJobState(job);
      String result = switch (state) {
        'preparing' || 'delivering' || 'paused' => 'running',
        'blocked' || 'interrupted' => 'failed',
        'undelivered' => job['reusedFrom'] != null ? 'reused' : 'built',
        _ => state,
      };
      _states[result] = (_states[result] ?? 0) + 1;
      if (job['status'] != 'succeeded' || state == 'delivering') continue;
      ProjectDelivery delivery = ProjectDelivery.of(job);
      if (delivery.failure.isNotEmpty) {
        undelivered++;
      } else if (delivery.delivered.isNotEmpty) {
        delivered++;
      } else {
        kept++;
      }
    }
  }

  final Map<String, int> _states = <String, int>{};
  int total = 0;

  /// Jobs whose jars were copied to at least one destination.
  int delivered = 0;

  /// Good builds a destination refused.
  int undelivered = 0;

  /// Good builds no destination takes.
  int kept = 0;

  int count(String state) => _states[state] ?? 0;
  int get active => count('running') + count('queued');
  int get done => total - active;

  /// Such as `1 failed, 2 running, 9 queued, 3 built, 4 reused`.
  String get states => <String>[
    for (String state in const <String>[
      'failed',
      'running',
      'queued',
      'built',
      'reused',
      'cancelled',
      'skipped',
      'not built',
    ])
      if (count(state) > 0) '${count(state)} $state',
  ].join(', ');

  /// Such as `11 delivered, 1 delivery failed`.
  String get deliveries => <String>[
    if (delivered > 0) '$delivered delivered',
    if (undelivered > 0) '$undelivered delivery failed',
    if (kept > 0) '$kept not delivered',
  ].join(', ');
}

/// A run's status in the dashboard's words. A run that ended without a
/// failure reads `finished`, because some of its targets may have been
/// reused rather than built.
String projectRunStatus(Map<String, Object?> run) {
  String status = projectText(run['status']);
  return status == 'succeeded' ? 'finished' : status;
}

/// The projects a run builds, such as `Iris, Adapt` or `Iris, Adapt +3`.
String projectRunProjects(Map<String, Object?> run) {
  Map<String, String> names = <String, String>{
    for (Map<String, Object?> project in projectMaps(run['projects']))
      projectText(project['id']): projectText(project['name'] ?? project['id']),
  };
  List<String> projects = <String>[];
  for (Map<String, Object?> job in projectMaps(run['jobs'])) {
    String id = projectText(job['project']);
    String name = names[id] ?? id;
    if (!projects.contains(name)) projects.add(name);
  }
  return projects.isEmpty
      ? 'No targets'
      : projects.length <= 3
      ? projects.join(', ')
      : '${projects.take(2).join(', ')} +${projects.length - 2}';
}

/// What a run did so far, such as `2/12: 1 running, 9 queued, 2 built`
/// or `2 built, 9 reused, 1 failed; 11 delivered`.
String projectRunOutcome(Map<String, Object?> run) {
  ProjectRunTally tally = ProjectRunTally.of(projectMaps(run['jobs']));
  String status = projectText(run['status']);
  if (status == 'queued') {
    return 'queued, ${tally.total == 1 ? '1 target' : '${tally.total} targets'}';
  }
  if (status == 'preparing' || status == 'running') {
    return '${tally.done}/${tally.total}: ${tally.states}';
  }
  String states = tally.total == 0 ? 'no targets' : tally.states;
  return '${status == 'cancelled' || status == 'interrupted' ? '$status: ' : ''}'
      '$states${tally.deliveries.isEmpty ? '' : '; ${tally.deliveries}'}';
}

/// A run as people read it: its projects, outcome and age, such as
/// `Iris, Adapt - 39 built, 2 failed; 39 delivered - 3h ago`.
String projectRunLabel(Map<String, Object?> run, DateTime now) {
  DateTime? created = DateTime.tryParse(projectText(run['createdAt']));
  return '${projectRunProjects(run)} - ${projectRunOutcome(run)}'
      '${created == null ? '' : ' - ${projectAge(created, now)}'}';
}

List<Map<String, Object?>> projectDashboardCatalog(
  List<Map<String, Object?>> catalog,
) => catalog
    .where((Map<String, Object?> project) {
      List<Map<String, Object?>> targets = projectMaps(project['targets']);
      return targets.isEmpty ||
          !targets.every((Map<String, Object?> target) {
            List<Map<String, Object?>> artifacts = projectMaps(
              target['artifacts'],
            );
            return artifacts.isNotEmpty &&
                artifacts.every(
                  (Map<String, Object?> artifact) =>
                      artifact['role'] == 'library',
                );
          });
    })
    .toList(growable: false);

const Set<String> _activeStates = <String>{'queued', 'preparing', 'running'};

/// Job states a rebuild of failed targets picks up.
const Set<String> projectUnfinishedStates = <String>{
  'failed',
  'blocked',
  'interrupted',
  'cancelled',
};

/// Mutable build switches the build prompt changes and the dashboard keeps.
class ProjectBuildOptions {
  ProjectBuildOptions({this.reuse = false, this.packaging = 'compact'});

  factory ProjectBuildOptions.fromJson(Map<String, Object?> json) =>
      ProjectBuildOptions(
        reuse: json['reuseUnchanged'] == true,
        packaging: json['packaging'] == 'local' ? 'local' : 'compact',
      );

  /// Whether a target with unchanged sources skips Gradle and serves its
  /// last jars.
  bool reuse;

  /// Leaves Gradle's Test tasks out. Not saved: a switch forgotten in an
  /// earlier session would ship untested jars.
  bool skipTests = false;
  String packaging;

  Map<String, Object?> toJson() => <String, Object?>{
    'reuseUnchanged': reuse,
    'packaging': packaging,
  };
}

class ProjectDashboardRow {
  const ProjectDashboardRow({
    required this.project,
    required this.target,
    required this.name,
    required this.job,
    required this.registered,
    this.runId,
    this.deliverable = false,
    this.current = false,
    this.waiting = '',
  });

  final String project;
  final String target;
  final String name;
  final Map<String, Object?> job;
  final bool registered;

  /// Whether `d` has jars to deliver for this target.
  final bool deliverable;

  /// The run [job] belongs to, or null before the target was built.
  final String? runId;

  /// Whether [job] belongs to a build that is running or waiting, or to the
  /// newest run when none is; otherwise the row shows an older result.
  final bool current;

  /// What a queued job waits behind.
  final String waiting;

  String get key => '$project:$target';
  String get status => job['deliveryStatus'] == 'running'
      ? 'delivering'
      : projectText(job['status'] ?? 'ready');

  /// [status] in the dashboard's words; see [projectJobState].
  String get displayStatus => projectJobState(job);
  List<String> get allocationDetails {
    final allocation = job['allocation'];
    if (allocation is! Map<String, Object?>) return const [];
    return [
      '${allocation['workers']} cores · ${allocation['reservedMiB']} MiB reserved',
      'Up to ${allocation['daemonHeapMiB']} MiB for Gradle · ${allocation['testForks']} test JVMs with ${allocation['forkHeapMiB']} MiB each',
      if (job['peakMemoryMiB'] case final int peak)
        <String>[
          if (job['typicalCores'] case final num cores)
            'Used ${cores.toStringAsFixed(1)} cores',
          'peak $peak MiB',
        ].join(' · '),
    ];
  }

  String get task => projectText(job['currentTask']);
  String get error => projectText(job['error']);
  ProjectDelivery get delivery => ProjectDelivery.of(job);
  String get warning => delivery.failure;
  String get logPath => projectText(job['logPath']);

  /// Where [job] was built from; see [projectSourceText].
  String get source => projectSourceText(job['source']);
  bool get active => const <String>{
    'queued',
    'preparing',
    'running',
    'delivering',
  }.contains(status);

  /// The one fact that explains [displayStatus]: the Gradle task of a running
  /// job, what a queued one waits behind, why a failed one failed, or where
  /// a finished one's jars went; then the source it was built from when that
  /// is not the working tree.
  String get detail => <String>[
    if (job['untested'] == true) 'untested',
    switch (displayStatus) {
      'queued' => waiting,
      'preparing' || 'running' || 'paused' || 'delivering' => task,
      'built' || 'reused' || 'undelivered' => delivery.text,
      'not built' => '',
      _ => projectText((job['error']?.toString() ?? '').split('\n').first),
    },
    source,
  ].where((String part) => part.isNotEmpty).join(' / ');

  String elapsed(DateTime now) {
    DateTime? started = DateTime.tryParse(projectText(job['startedAt']));
    if (started == null) return '-';
    DateTime? finished = DateTime.tryParse(projectText(job['finishedAt']));
    if (finished == null && !active) return '-';
    return formatCompactDuration((finished ?? now).difference(started));
  }

  /// [elapsed] for a job of the current build, otherwise how long ago the
  /// older result finished.
  String time(DateTime now) {
    DateTime? finished = DateTime.tryParse(projectText(job['finishedAt']));
    return current || finished == null
        ? elapsed(now)
        : projectAge(finished, now);
  }
}

/// What the queued [job] of [run] waits behind.
String _waiting(
  Map<String, Object?> job,
  Map<String, Object?> run,
  Map<String, Map<String, Object?>> jobs,
) {
  if (job['waitReason'] case final String reason when reason.isNotEmpty) {
    return projectText(reason);
  }
  Map<String, Object?>? target = projectMaps(run['projects'])
      .where((Map<String, Object?> project) => project['id'] == job['project'])
      .expand((Map<String, Object?> project) => projectMaps(project['targets']))
      .where((Map<String, Object?> target) => target['id'] == job['target'])
      .firstOrNull;
  Object? properties = target?['artifactProperties'];
  List<String> unmet = <String>{
    if (target?['dependsOn'] case List<Object?> depends)
      ...depends.map(projectText),
    if (properties is Map<String, Object?>)
      ...properties.values.map(projectText),
  }.where((String key) => jobs[key]?['status'] != 'succeeded').toList();
  return unmet.isEmpty
      ? 'waiting for a free slot'
      : 'after ${unmet.join(', ')}';
}

/// One row per catalog target with the job that says most about it across
/// [run] and [earlier] runs (newest first), then history rows for targets
/// [run] built that left the catalog. Rows are deliverable when [retained]
/// lists them, or without it (a run picked from history) when their build
/// succeeded.
List<ProjectDashboardRow> projectDashboardRows(
  List<Map<String, Object?>> catalog,
  Map<String, Object?>? run, {
  Iterable<Map<String, Object?>> earlier = const <Map<String, Object?>>[],
  Set<String>? retained,
}) {
  String jobKey(Map<String, Object?> job) =>
      projectText(job['key'] ?? '${job['project']}:${job['target']}');
  List<Map<String, Object?>> sources = <Map<String, Object?>>[?run, ...earlier];
  bool live(Map<String, Object?> source) =>
      _activeStates.contains(source['status']);
  Set<String> current = <String>{
    for (Map<String, Object?> source in sources)
      if (live(source)) projectText(source['id']),
  };
  if (current.isEmpty && run != null) current.add(projectText(run['id']));
  // A run that stopped without closing its jobs left them reading queued or
  // running; nothing is building them any more.
  Map<String, Object?> settled(
    Map<String, Object?> job,
    Map<String, Object?> source,
  ) => live(source) || !_activeStates.contains(job['status'])
      ? job
      : <String, Object?>{...job, 'status': 'interrupted'};
  // A job a live build is working on wins, then one it has queued, then the
  // newest that ran. A run that cancelled a target before starting it says
  // nothing about its build, so it shows only when nothing else does.
  int rank(Map<String, Object?> job) {
    Object? status = job['status'];
    if (status == 'preparing' ||
        status == 'running' ||
        job['deliveryStatus'] == 'running') {
      return 0;
    }
    if (status == 'queued') return 1;
    return job['startedAt'] != null ||
            !<Object?>{'cancelled', 'interrupted'}.contains(status)
        ? 2
        : 3;
  }

  Map<String, (Map<String, Object?>, Map<String, Object?>, int)> latest =
      <String, (Map<String, Object?>, Map<String, Object?>, int)>{};
  for (Map<String, Object?> source in sources) {
    for (Map<String, Object?> raw in projectMaps(source['jobs'])) {
      Map<String, Object?> job = settled(raw, source);
      String key = jobKey(job);
      int order = rank(job);
      int best = latest[key]?.$3 ?? 4;
      // Of two queued builds of a target, the older run starts first.
      if (order < best || (order == 1 && best == 1)) {
        latest[key] = (job, source, order);
      }
    }
  }
  ProjectDashboardRow row(
    String project,
    String target,
    String name,
    Map<String, Object?> job,
    Map<String, Object?>? source, {
    required bool registered,
  }) {
    String key = '$project:$target';
    return ProjectDashboardRow(
      project: project,
      target: target,
      name: name,
      job: job,
      registered: registered,
      runId: source == null ? null : projectText(source['id']),
      deliverable: retained?.contains(key) ?? job['status'] == 'succeeded',
      current: source != null && current.contains(projectText(source['id'])),
      waiting: source == null || job['status'] != 'queued'
          ? ''
          : _waiting(job, source, <String, Map<String, Object?>>{
              for (Map<String, Object?> other in projectMaps(source['jobs']))
                jobKey(other): other,
            }),
    );
  }

  List<ProjectDashboardRow> rows = <ProjectDashboardRow>[];
  Set<String> keys = <String>{};
  for (Map<String, Object?> project in projectDashboardCatalog(catalog)) {
    String id = projectText(project['id']);
    for (Map<String, Object?> target in projectMaps(project['targets'])) {
      String targetId = projectText(target['id']);
      String key = '$id:$targetId';
      if (!keys.add(key)) continue;
      rows.add(
        row(
          id,
          targetId,
          projectText(project['name'] ?? id),
          latest[key]?.$1 ?? const <String, Object?>{},
          latest[key]?.$2,
          registered: true,
        ),
      );
    }
  }
  for (Map<String, Object?> raw in projectMaps(run?['jobs'])) {
    Map<String, Object?> job = settled(raw, run!);
    if (!keys.add(jobKey(job))) continue;
    String project = projectText(job['project']);
    Map<String, Object?>? definition = catalog
        .where((Map<String, Object?> item) => item['id'] == project)
        .firstOrNull;
    rows.add(
      row(
        project,
        projectText(job['target']),
        projectText(definition?['name'] ?? project),
        job,
        run,
        registered: false,
      ),
    );
  }
  return rows;
}
