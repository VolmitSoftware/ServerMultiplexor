import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/monitor_detail_model.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/monitor/monitor_hitbox.dart';
import 'package:multiplexor/services/monitor/monitor_model.dart';
import 'package:multiplexor/services/monitor/monitor_network_tree.dart';
import 'package:multiplexor/services/runtime_state.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

import 'support/console_controls.dart';

final DateTime _now = DateTime.utc(2026, 11, 11, 12);

/// Control characters left after SGR styling is removed: any of them in a
/// row either moves the cursor or is drawn as something other than one cell.
final RegExp _controls = RegExp(r'[\x00-\x1f\x7f-\x9f]');

void _expectCleanFrame(List<String> rows, int columns, int lines) {
  expect(rows.join('\n').split('\n'), hasLength(lines));
  for (final String row in rows) {
    final String plain = Ansi.strip(row);
    expect(plain, isNot(matches(_controls)), reason: 'row: $plain');
    expect(plain.length, lessThanOrEqualTo(columns));
  }
}

MetricSample _sample(String instance) => MetricSample(
  ts: _now,
  instance: instance,
  state: RuntimeState.running,
  port: 25565,
  tps: 20,
  cpuPercent: 10,
  rssBytes: 1 << 30,
  version: 'Paper\t26.3\x07',
  logPath: '/srv/x/logs/la\ttest.log',
);

void main() {
  group('monitorPlainText', () {
    test('turns line breaks and tabs into spaces', () {
      expect(monitorPlainText('a\nb\r\nc\td'), 'a b  c d');
    });

    test('drops escape sequences and other control characters', () {
      expect(
        monitorPlainText('\x1B[31mred\x1B[0m\x07!\x1B]0;t\x07'),
        'red ! ]0;t ',
      );
    });

    test('leaves printable text untouched', () {
      const String text = 'Paper 26.3 · José';
      expect(monitorPlainText(text), same(text));
    });
  });

  group('frames never carry raw control characters', () {
    final MonitorTheme theme = MonitorTheme.detect(
      env: const <String, String>{
        'COLORTERM': 'truecolor',
        'TERM': 'xterm-256color',
      },
      isTty: true,
    );

    test('a multi-line capture error stays on the header row', () {
      final MonitorFrame frame = buildMonitorFrame(
        snapshot: const MonitorSnapshot(
          instances: <String>[],
          history: <String, List<MetricSample>>{},
          consumerName: 'local',
          groupedLocal: true,
          captureError: 'plugin: Bad state: Metrics failed\n  hint: run doctor',
        ),
        selectedIndex: 0,
        frame: -1,
        columns: 100,
        lines: 24,
        theme: theme,
        range: const Duration(minutes: 15),
        now: _now,
        clockNow: _now,
      );
      _expectCleanFrame(frame.rows, 100, 24);
      expect(Ansi.strip(frame.rows[1]), contains('Metrics failed   hint'));
    });

    test('notices, log tails and network names are flattened', () {
      const String id = 'plugin/lobby';
      final MonitorFrame frame = buildMonitorFrame(
        snapshot: MonitorSnapshot(
          instances: const <String>[id],
          history: <String, List<MetricSample>>{
            id: <MetricSample>[_sample(id)],
          },
          consumerName: 'local',
          groupedLocal: true,
          instanceConsumers: const <String, ConsumerProfile>{
            id: ConsumerProfile.plugin,
          },
          networkRows: const <String, MonitorNetworkRow>{
            id: MonitorNetworkRow(
              network: 'hub\nnet',
              proxy: 'plugin/proxy',
              port: 25577,
              alias: 'lob\tby',
            ),
          },
        ),
        selectedIndex: 0,
        frame: -1,
        columns: 140,
        lines: 48,
        theme: theme,
        range: const Duration(minutes: 15),
        now: _now,
        clockNow: _now,
        notice: 'Started lobby\nport 25565',
        logLines: const <String>['\x1B[32m[INFO]\x1B[0m\tDone\x07', 'two'],
      );
      _expectCleanFrame(frame.rows, 140, 48);
    });

    test('the detail view flattens log lines and the log badge', () {
      final MonitorFrame frame = buildDetailFrame(
        instance: 'plugin/lobby',
        history: <MetricSample>[_sample('plugin/lobby')],
        controls: consoleControls(const <String>[
          '\x1B[31mred\x1B[0m\tTab\x07',
          'a\rb',
        ]),
        frame: -1,
        columns: 120,
        lines: 40,
        theme: theme,
        range: const Duration(minutes: 15),
        now: _now,
      );
      _expectCleanFrame(frame.rows, 120, 40);
      expect(frame.rows.join(), isNot(contains('\x1B[31m')));
    });
  });
}
