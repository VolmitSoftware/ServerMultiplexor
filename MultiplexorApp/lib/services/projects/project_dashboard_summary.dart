import 'dart:convert';

import 'project_dashboard_model.dart';

/// The project:target keys a `build` command asks for.
List<String> _buildKeys(
  List<String> arguments,
  List<Map<String, Object?>> catalog,
) {
  String? option(String name) {
    int index = arguments.indexOf('--$name');
    return index < 0 || index + 1 >= arguments.length
        ? null
        : arguments[index + 1];
  }

  String? targets = option('targets');
  if (targets != null) return targets.split(',');
  String? project = arguments.length > 1 && !arguments[1].startsWith('--')
      ? arguments[1]
      : null;
  String? target = option('target');
  if (project != null && target != null) {
    return <String>[
      for (String id in target.split(',')) '$project:${id.trim()}',
    ];
  }
  return <String>[
    for (Map<String, Object?> item in catalog)
      if (project == null || item['id'] == project)
        for (Map<String, Object?> entry in projectMaps(item['targets']))
          '${item['id']}:${entry['id']}',
  ];
}

/// [keys] in a few words: up to three by name, otherwise counted.
String projectTargetsText(
  List<String> keys,
  List<Map<String, Object?>> catalog,
) {
  Map<String, String> names = <String, String>{
    for (Map<String, Object?> project in catalog)
      projectText(project['id']): projectText(project['name'] ?? project['id']),
  };
  String name(String key) {
    List<String> parts = key.split(':');
    return '${names[parts.first] ?? parts.first} ${parts.skip(1).join(':')}';
  }

  if (keys.length <= 3) return keys.map(name).join(', ');
  Set<String> projects = keys.map((String key) => key.split(':').first).toSet();
  return projects.length == 1
      ? '${names[projects.single] ?? projects.single}: ${keys.length} targets'
      : '${keys.length} targets in ${projects.length} projects';
}

/// One footer line for a finished dashboard command, read from its JSON
/// result or its last error.
String projectCommandSummary(
  List<String> arguments, {
  required int code,
  required List<String> output,
  required List<String> errors,
  required List<Map<String, Object?>> catalog,
  int retried = 0,
}) {
  String command = arguments.firstOrNull ?? '';
  if (code != 0) {
    String verb = switch (command) {
      'build' => 'Build',
      'retry' => 'Rebuild',
      'deploy' => 'Delivery',
      'destination' => 'Saving the destination',
      'limits' => 'Saving limits',
      'source' => 'Saving the source',
      'scan' => 'Scan',
      'cancel' => 'Cancel',
      'kill' => 'Kill',
      _ => command,
    };
    String reason =
        errors.where((String line) => line.trim().isNotEmpty).lastOrNull ??
        'exit code $code';
    return '$verb failed: ${projectText(reason.split('\n').first)}';
  }
  Map<String, Object?>? result;
  for (String chunk in output.reversed) {
    try {
      Object? decoded = jsonDecode(chunk);
      if (decoded is Map<String, Object?>) {
        result = decoded;
        break;
      }
    } on FormatException {
      continue;
    }
  }
  switch (command) {
    case 'build':
      return 'Queued ${projectTargetsText(_buildKeys(arguments, catalog), catalog)}';
    case 'retry':
      return 'Queued a rebuild of ${retried == 1 ? '1 failed target' : '$retried failed targets'}';
    case 'deploy':
      List<String> files = <String>[
        for (Map<String, Object?> action in projectMaps(result?['actions']))
          if (action['action'] != 'remove') projectText(action['file']),
      ];
      String delivered = files.length == 1
          ? files.single
          : projectFilesText(files);
      return result?['kind'] == 'remote'
          ? 'Uploaded $delivered to ${projectText(result!['server'])} '
                '${projectText(result['directory'])}'
                '${result['restarted'] == true ? ' and restarted it' : ''}'
          : 'Delivered $delivered to ${projectText(result?['destination'])}';
    case 'destination':
      Object? removed = result?['removed'];
      return removed is Map<String, Object?>
          ? 'Removed destination ${projectText(removed['name'])}'
          : 'Saved destination ${projectText(result?['name'])}';
    case 'limits':
      if (result?['mode'] == 'hold') return 'New builds on hold · p to resume';
      if (result?['mode'] == 'quiet') {
        return 'Quiet mode · new builds use one worker';
      }
      if (result?['auto'] == true) {
        return 'Automatic build allocation enabled';
      }
      final jobs = result?['jobs'];
      final workers = result?['workers'];
      return 'Limits saved: $jobs ${jobs == 1 ? 'job' : 'jobs'}, ${result?['memoryMiB']} MiB, '
          '$workers ${workers == 1 ? 'worker' : 'workers'}, ${result?['cacheGiB']} GiB cache';
    case 'scan':
      int count = projectMaps(result?['projects']).length;
      return 'Scanned ${count == 1 ? '1 project' : '$count projects'}';
    case 'source':
      String project = projectText(result?['project']);
      String name = projectText(
        catalog
                .where((Map<String, Object?> item) => item['id'] == project)
                .firstOrNull?['name'] ??
            project,
      );
      String source = projectSourceText(result?['source']);
      return '$name source: ${source.isEmpty ? 'working tree' : source}';
    case 'cancel':
      return 'Cancelling the running build';
    case 'kill':
      return 'Killed the build and trashed its files';
  }
  return projectText(
    output.lastWhere(
      (String line) => !line.trimLeft().startsWith('{'),
      orElse: () => '$command done',
    ),
  );
}
