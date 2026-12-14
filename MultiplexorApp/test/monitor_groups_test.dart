import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/monitor/monitor_groups.dart';
import 'package:multiplexor/services/monitor/monitor_hitbox.dart';
import 'package:multiplexor/services/monitor/monitor_model.dart';
import 'package:multiplexor/services/runtime_state.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

final DateTime _now = DateTime.utc(2026, 9, 28);

MonitorSnapshot _fleet({int perGroup = 1, String? projectSummary}) {
  List<String> instances = <String>[
    for (ConsumerProfile consumer in ConsumerProfile.values)
      for (int index = 0; index < perGroup; index++)
        '${consumer.shortName}:server-$index',
  ];
  return MonitorSnapshot(
    instances: instances,
    consumerName: 'all',
    projectSummary: projectSummary,
    groupedLocal: true,
    instanceConsumers: <String, ConsumerProfile>{
      for (String instance in instances)
        instance: ConsumerProfile.parse(instance.split(':').first)!,
    },
    displayNames: <String, String>{
      for (String instance in instances) instance: instance.split(':').last,
    },
    primaryInstances: <String>{
      for (ConsumerProfile consumer in ConsumerProfile.values)
        if (perGroup > 0) '${consumer.shortName}:server-0',
    },
    history: <String, List<MetricSample>>{
      for (String instance in instances)
        instance: <MetricSample>[
          MetricSample(
            ts: _now,
            instance: instance,
            state: RuntimeState.stopped,
            port: 25565 + instances.indexOf(instance),
          ),
        ],
    },
  );
}

MonitorFrame _frame(
  MonitorSnapshot snapshot, {
  int selected = 0,
  int columns = 80,
  int lines = 24,
  List<String>? logLines,
}) => buildMonitorFrame(
  snapshot: snapshot,
  selectedIndex: selected,
  logLines: logLines,
  frame: 0,
  columns: columns,
  lines: lines,
  theme: MonitorTheme.plain(),
  range: const Duration(minutes: 15),
  now: _now,
  clockNow: _now,
);

void main() {
  test('the selected live server shows its console alongside metrics', () {
    const id = 'plugin/active';
    final snapshot = MonitorSnapshot(
      instances: const [id],
      consumerName: 'plugin',
      groupedLocal: true,
      history: {
        id: [
          MetricSample(
            ts: _now,
            instance: id,
            state: RuntimeState.running,
            cpuPercent: 12,
            rssBytes: 12345678,
            port: 25565,
          ),
        ],
      },
    );
    for (final height in [24, 32]) {
      final frame = _frame(
        snapshot,
        lines: height,
        logLines: const ['older line', 'latest line', ' > ', ''],
      );
      final text = frame.rows.join('\n');
      expect(text, contains('CPU'));
      expect(text, contains('latest line'));
      expect(text, contains('O CONSOLE'));
      if (height == 32) expect(text, contains('older line'));
    }
    expect(
      _frame(snapshot, columns: 40, lines: 12).hitboxes.map((hit) => hit.id),
      contains(actConsoleHitId),
    );
  });

  test('home keeps the project, focused server and core actions on screen', () {
    final snapshot = _fleet(perGroup: 6, projectSummary: 'Project Iris');
    final selected = snapshot.instances.length - 1;
    for (final (width, height) in [
      (24, 5),
      (36, 7),
      (40, 12),
      (41, 12),
      (42, 12),
      (48, 8),
      (52, 12),
      (53, 12),
      (80, 24),
      (120, 32),
    ]) {
      final frame = _frame(
        snapshot,
        selected: selected,
        columns: width,
        lines: height,
      );
      final rows = frame.rows.map(Ansi.strip).toList();
      final size = '${width}x$height';
      expect(rows, hasLength(height), reason: size);
      expect(
        rows.every((row) => Ansi.visibleLength(row) == width),
        isTrue,
        reason: size,
      );
      expect(rows.join('\n'), contains('Project Iris'), reason: size);
      expect(rows.last, contains('q quit'), reason: size);
      final server = frame.hitboxes.singleWhere(
        (hit) => hit.id == '$serverHitPrefix${snapshot.instances[selected]}',
      );
      expect(rows[server.row], contains('server-5'), reason: size);
      for (final (id, label) in [
        (wsNewHitId, 'n new'),
        (wsProjectsHitId, 'p projects'),
        (wsConsolesHitId, width < 27 ? 'g logs' : 'g consoles'),
      ]) {
        final action = frame.hitboxes.singleWhere((hit) => hit.id == id);
        expect(action.colEnd, lessThanOrEqualTo(width), reason: size);
        final text = rows[action.row].substring(action.colStart, action.colEnd);
        expect(
          text.toLowerCase().replaceFirst('+ ', ''),
          contains(label),
          reason: size,
        );
        expect(
          hitTest(frame.hitboxes, row: action.row, col: action.colStart),
          id,
          reason: size,
        );
      }
    }
  });

  test('empty home still offers creation, projects and consoles', () {
    final frame = _frame(_fleet(perGroup: 0), columns: 48, lines: 8);
    expect(
      frame.hitboxes.map((hit) => hit.id),
      containsAll([wsNewHitId, wsProjectsHitId, wsConsolesHitId]),
    );
  });

  test('only populated consumers share the available rows', () {
    MonitorSnapshot snapshot = MonitorSnapshot(
      instances: const <String>['plugin/demo', 'neoforge/demo'],
      history: const <String, List<MetricSample>>{},
      consumerName: 'local',
      groupedLocal: true,
      instanceConsumers: const <String, ConsumerProfile>{
        'plugin/demo': ConsumerProfile.plugin,
        'neoforge/demo': ConsumerProfile.neoforge,
      },
    );
    MonitorFrame frame = _frame(snapshot, lines: 40);
    expect(
      frame.rows.take(37).every((String row) => row.trim().isNotEmpty),
      isTrue,
    );
    List<MonitorHitbox> padding = frame.hitboxes
        .where((MonitorHitbox box) => box.kind == MonitorHitKind.listArea)
        .toList();
    expect(padding, isNotEmpty);
    expect(padding.last.id, startsWith('servers:area:'));
    expect(frame.rows[padding.last.row].trim(), isNotEmpty);
    expect(
      frame.hitboxes.any(
        (MonitorHitbox box) =>
            box.row == padding.last.row && box.kind == MonitorHitKind.serverRow,
      ),
      isFalse,
    );
  });

  test('every overflowing server has a visible row when focused', () {
    MonitorSnapshot snapshot = _fleet(perGroup: 40);
    for (int selected = 0; selected < snapshot.instances.length; selected++) {
      MonitorFrame frame = _frame(snapshot, selected: selected);
      expect(
        frame.hitboxes.any(
          (MonitorHitbox box) =>
              box.id == '$serverHitPrefix${snapshot.instances[selected]}',
        ),
        isTrue,
      );
      expect(frame.rows, hasLength(24));
    }
  });

  test('all groups and right-side ports and primary controls fit at 80x24', () {
    MonitorSnapshot snapshot = _fleet();
    MonitorFrame frame = _frame(snapshot);
    List<String> rows = frame.rows.map(Ansi.strip).toList();
    int previousGroupRow = -1;
    for (ConsumerProfile consumer in ConsumerProfile.values) {
      final row = rows.indexWhere(
        (line) =>
            line.contains(monitorConsumerTag(consumer, MonitorTheme.plain())),
      );
      expect(row, greaterThan(previousGroupRow));
      previousGroupRow = row;
      String instance = '${consumer.shortName}:server-0';
      MonitorHitbox primary = frame.hitboxes.singleWhere(
        (MonitorHitbox box) => box.id == '$primaryHitPrefix$instance',
      );
      expect(primary.colStart, 71);
      expect(
        rows[primary.row].substring(primary.colStart, primary.colEnd),
        contains('[x]'),
      );
      expect(rows[primary.row], contains('${snapshot.portFor(instance)}'));
      expect(
        hitTest(frame.hitboxes, row: primary.row, col: 75),
        '$primaryHitPrefix$instance',
      );
      expect(
        hitTest(frame.hitboxes, row: primary.row, col: 12),
        '$serverHitPrefix$instance',
      );
    }
    expect(rows, hasLength(24));
    expect(rows.every((String row) => row.length == 80), isTrue);
    expect(rows.join('\n'), isNot(contains('CONSUMER')));
  });

  test('empty home has a single general server action', () {
    final frame = _frame(_fleet(perGroup: 0));
    expect(frame.hitboxes.where((box) => box.id == wsNewHitId), hasLength(1));
    expect(frame.rows.join(), isNot(contains('Create first server')));
  });

  test('deep selection stays visible with a single fleet range', () {
    MonitorSnapshot snapshot = _fleet(perGroup: 40);
    MonitorFrame frame = _frame(snapshot, selected: 159);
    expect(
      frame.hitboxes.any(
        (MonitorHitbox box) => box.id == 'server:neoforge:server-39',
      ),
      isTrue,
    );
    expect(frame.hitboxes.where((box) => box.id == wsNewHitId), hasLength(1));
    expect(frame.rows.any((String row) => row.contains('/160')), isTrue);
    expect(
      frame.rows.every((String row) => Ansi.visibleLength(row) == 80),
      isTrue,
    );
  });

  test('wide frames retain metrics and aligned primary controls', () {
    MonitorFrame frame = _frame(_fleet(perGroup: 2), columns: 160, lines: 40);
    expect(frame.rows.join('\n'), contains('TREND'));
    expect(frame.rows.join('\n'), contains('PLAYERS'));
    for (MonitorHitbox box in frame.hitboxes.where(
      (MonitorHitbox box) => box.id.startsWith(primaryHitPrefix),
    )) {
      expect(box.colEnd, 158);
      expect(
        Ansi.strip(frame.rows[box.row]).substring(box.colStart, box.colEnd),
        matches(r'\[[ x]\]'),
      );
    }
  });
}
