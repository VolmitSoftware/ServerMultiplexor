import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/monitor_detail_model.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/monitor/monitor_model.dart';
import 'package:multiplexor/services/runtime_state.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

import 'support/console_controls.dart';

final DateTime _now = DateTime.utc(2026, 11, 11, 17);

/// [count] samples two seconds apart ending at [_now]. Every 400th stretch
/// of 20 samples is a stop, so run-start detection has edges to find.
List<MetricSample> _history(
  String instance,
  int count, {
  double Function(int index)? cpu,
  int Function(int index)? maxPlayers,
}) => <MetricSample>[
  for (int i = 0; i < count; i++)
    MetricSample(
      ts: _now.subtract(Duration(seconds: 2 * (count - 1 - i))),
      instance: instance,
      state: i % 400 < 20 ? RuntimeState.stopped : RuntimeState.running,
      port: 25565,
      players: i % 400 < 20 ? null : (i ~/ 30) % 9,
      maxPlayers: maxPlayers?.call(i) ?? 20,
      tps: i % 400 < 20 ? null : 14 + (i * 7 % 13) / 2,
      cpuPercent: i % 400 < 20 ? null : cpu?.call(i) ?? 10 + (i * 11 % 40),
      rssBytes: i % 400 < 20 ? null : (2 << 30) + (i * 37 % 89) * 9000000,
      networkRxPacketsPerSecond: 30.0 + i % 7,
      networkTxPacketsPerSecond: 20.0 + i % 3,
      uptimeSeconds: 100 + i * 2,
      version: 'Paper 26.3',
      logPath: '/srv/$instance/logs/latest.log',
    ),
];

/// [history] cut by hand to the samples at or after [start] plus the one
/// sample before them, independent of the code under test.
List<MetricSample> _recent(List<MetricSample> history, DateTime start) {
  int first = history.indexWhere((MetricSample s) => !s.ts.isBefore(start));
  if (first < 0) first = history.length;
  return history.sublist(first == 0 ? 0 : first - 1);
}

MonitorSnapshot _snapshot(Map<String, List<MetricSample>> history) =>
    MonitorSnapshot(
      instances: history.keys.toList(),
      history: history,
      consumerName: 'local',
      groupedLocal: true,
      instanceConsumers: <String, ConsumerProfile>{
        for (final String id in history.keys) id: ConsumerProfile.plugin,
      },
    );

void main() {
  final MonitorTheme theme = MonitorTheme.detect(
    env: const <String, String>{
      'COLORTERM': 'truecolor',
      'LANG': 'en_US.UTF-8',
      'TERM': 'xterm-256color',
    },
    isTty: true,
  );

  group('monitorHistorySince', () {
    final List<MetricSample> history = _history('plugin/a', 100);

    test('keeps the window and the one sample before it', () {
      final DateTime start = _now.subtract(const Duration(seconds: 21));
      final List<MetricSample> kept = monitorHistorySince(history, start);
      expect(kept.first.ts, _now.subtract(const Duration(seconds: 22)));
      expect(kept.last, same(history.last));
      expect(kept, hasLength(12));
    });

    test('returns the history itself when nothing precedes the window', () {
      expect(
        monitorHistorySince(history, _now.subtract(const Duration(days: 1))),
        same(history),
      );
    });

    test('keeps only the last sample when all of them are older', () {
      final List<MetricSample> kept = monitorHistorySince(
        history,
        _now.add(const Duration(minutes: 1)),
      );
      expect(kept, <MetricSample>[history.last]);
    });

    test('handles an empty history', () {
      expect(monitorHistorySince(const <MetricSample>[], _now), isEmpty);
    });
  });

  group('frames read only the visible window', () {
    // Six hours at two seconds per sample, against a 15-minute window.
    final Map<String, List<MetricSample>> full = <String, List<MetricSample>>{
      'plugin/a': _history('plugin/a', 10800),
      'plugin/b': _history('plugin/b', 10800),
    };
    for (final Duration range in <Duration>[
      const Duration(minutes: 15),
      const Duration(hours: 1),
    ]) {
      final DateTime start = _now.subtract(range);
      final Map<String, List<MetricSample>> recent =
          <String, List<MetricSample>>{
            for (final MapEntry<String, List<MetricSample>> entry
                in full.entries)
              entry.key: _recent(entry.value, start),
          };

      test(
        'landing frame matches a window-only history at ${range.inMinutes}m',
        () {
          List<String> frame(Map<String, List<MetricSample>> history) =>
              buildMonitorFrame(
                snapshot: _snapshot(history),
                selectedIndex: 0,
                frame: -1,
                columns: 180,
                lines: 56,
                theme: theme,
                range: range,
                now: _now,
                clockNow: _now,
                logLines: const <String>['log line'],
              ).rows;
          expect(frame(full), frame(recent));
        },
      );

      test(
        'detail frame matches a window-only history at ${range.inMinutes}m',
        () {
          List<String> frame(List<MetricSample> history) => buildDetailFrame(
            instance: 'plugin/a',
            history: history,
            controls: consoleControls(const <String>['log line']),
            frame: -1,
            columns: 160,
            lines: 50,
            theme: theme,
            range: range,
            now: _now,
          ).rows;
          expect(frame(full['plugin/a']!), frame(recent['plugin/a']!));
        },
      );
    }
  });

  group('detail axis ceilings follow the visible window', () {
    // An old spike two hours back, well outside the 15-minute window.
    final List<MetricSample> history = _history(
      'plugin/a',
      7200,
      cpu: (int index) => index == 100 ? 450 : 30,
      maxPlayers: (int index) => index == 100 ? 500 : 20,
    );
    final String text = buildDetailFrame(
      instance: 'plugin/a',
      history: history,
      controls: consoleControls(const <String>[]),
      frame: -1,
      columns: 160,
      lines: 50,
      theme: MonitorTheme.plain(),
      range: const Duration(minutes: 15),
      now: _now,
    ).rows.map(Ansi.strip).join('\n');

    test('the CPU axis tops out at 100 rather than an old 450 peak', () {
      expect(text, isNot(contains('450')));
      expect(text, contains('100 '));
    });

    test('the players axis uses the window slot count, not an old 500', () {
      expect(text, isNot(contains('500')));
    });
  });
}
