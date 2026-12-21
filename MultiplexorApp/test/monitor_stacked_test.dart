import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/monitor_frame_util.dart';
import 'package:multiplexor/services/monitor/monitor_hitbox.dart';
import 'package:multiplexor/services/monitor/monitor_modal.dart';
import 'package:multiplexor/services/monitor/monitor_model.dart';
import 'package:multiplexor/services/monitor/monitor_nebula.dart';
import 'package:multiplexor/services/runtime_state.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/nebula.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

final now = DateTime.utc(2026, 10, 30, 19, 2);
final ice = MonitorTheme.detect(
  env: {'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

MonitorFrame dashboard({
  int columns = 120,
  int lines = 36,
  int count = 4,
  int focus = 0,
  MonitorTheme? theme,
  bool remote = false,
  bool blocked = false,
  Set<String> checked = const {},
  String? error,
  bool wide = false,
  String? firstName,
  bool interactive = true,
  MonitorLayout? layout,
  String? pressed,
  Map<String, String> pending = const {},
}) {
  final names = List.generate(count, (i) => 'srv-$i');
  final snap = MonitorSnapshot(
    instances: names,
    groupedLocal: !remote,
    consumerName: remote ? 'remote:main' : 'Local',
    view: remote ? MonitorView.remote : MonitorView.local,
    projectSummary: 'Project Iris',
    captureError: error,
    lastSuccessfulCapture: now,
    displayNames: {
      if (wide)
        for (final id in names) id: '東京🌲-$id',
      'srv-0': ?firstName,
    },
    instanceConsumers: {
      for (int i = 0; i < count; i++) names[i]: ConsumerProfile.values[i % 4],
    },
    primaryInstances: const {'srv-0'},
    operationBlockReasons: blocked ? {'srv-0': 'Maintenance'} : const {},
    advertisedEndpoints: remote
        ? {'srv-0': 'play.example.org:25565'}
        : const {},
    history: {
      for (int i = 0; i < count; i++)
        names[i]: [
          for (int j = 0; j < (i == 0 ? 60 : 1); j++)
            MetricSample(
              instance: names[i],
              ts: now.subtract(Duration(seconds: 15 * (59 - j))),
              state: i == 0 ? RuntimeState.running : RuntimeState.stopped,
              cpuPercent: i == 0 ? 12.0 + (j % 8) : null,
              tps: i == 0 ? 20 : null,
              port: 25565 + i,
              players: i == 0 ? 3 : null,
              maxPlayers: 20,
            ),
        ],
    },
  );
  return buildMonitorFrame(
    snapshot: snap,
    selectedIndex: focus,
    columns: columns,
    lines: lines,
    theme: theme ?? ice,
    frame: -1,
    now: now,
    clockNow: now,
    range: const Duration(minutes: 15),
    logLines: const ['old', '\x1b[31mlatest line\x1b[0m', ' > ', ''],
    checkedInstances: checked,
    interactive: interactive,
    monitorLayout: layout,
    updateLabel: 'u CHECK FOR UPDATE',
    pressedId: pressed,
    pending: pending,
  );
}

void main() {
  test(
    'Versions is clickable across the Local header at every dashboard width',
    () {
      for (final columns in [56, 61, 62, 65, 71, 72, 76, 79, 80, 120]) {
        for (final count in [0, 3]) {
          for (final lines in [18, 36]) {
            final frame = dashboard(
              columns: columns,
              lines: lines,
              count: count,
            );
            final row = lines >= 30 ? 1 : 0;
            final header = Ansi.strip(frame.rows[row]);
            expect(header, contains('Local    Remote'));
            expect(header, contains('V Versions'));
            if (count > 0) {
              expect(header, contains('h Hide'));
              expect(header, contains('+ New'));
            }
            final x = header.indexOf('V Versions');
            for (int y = 0; y <= row * 2; y++) {
              for (int i = x; i < x + 'V Versions'.length; i++) {
                expect(
                  hitTest(frame.hitboxes, row: y, col: i),
                  serverVersionsHitId,
                  reason: header,
                );
              }
            }
          }
        }
        final remote = dashboard(columns: columns, remote: true);
        expect(Ansi.strip(remote.rows.join()), isNot(contains('V Versions')));
        expect(
          remote.hitboxes.map((b) => b.id),
          isNot(contains(serverVersionsHitId)),
        );
      }
    },
  );

  test('pending state follows identities, with no conflicting buttons', () {
    for (final remote in [false, true]) {
      for (final (columns, lines) in [(120, 36), (56, 18), (48, 16)]) {
        final frame = dashboard(
          columns: columns,
          lines: lines,
          remote: remote,
          pending: {'srv-0': 'STOPPING', 'srv-1': 'STARTING'},
        );
        final rows = frame.rows.map(Ansi.strip).toList();
        expect(
          rows.any((r) => r.contains('srv-0') && r.contains('STOPPING')),
          isTrue,
          reason: rows.join('\n'),
        );
        if (columns >= 56) {
          expect(
            rows.any((r) => r.contains('srv-1') && r.contains('STARTING')),
            isTrue,
            reason: rows.join('\n'),
          );
        }
        expect(
          frame.hitboxes.map((box) => box.id),
          isNot(contains(actStopHitId)),
        );
        expect(
          frame.hitboxes.map((box) => box.id),
          isNot(contains(actConsoleHitId)),
        );
      }
    }
    final moved = dashboard(focus: 1, pending: {'srv-0': 'STOPPING'});
    expect(moved.hitboxes.map((box) => box.id), contains(actMoreHitId));
    final hidden = dashboard(
      layout: MonitorLayout()..listHidden = true,
      pending: {'srv-0': 'RESTARTING'},
    );
    expect(Ansi.strip(hidden.rows.join('\n')), contains('RESTARTING'));
    final checked = dashboard(
      checked: {'srv-0', 'srv-1'},
      pending: {'srv-0': 'STOPPING'},
    );
    expect(
      checked.hitboxes.map((box) => box.id),
      isNot(contains(bulkStartHitId)),
    );
    expect(
      checked.hitboxes.map((box) => box.id),
      contains(clearSelectionHitId),
    );
  });
  test('a short Local header keeps the Versions shortcut available', () {
    for (final (w, h) in [(38, 10), (41, 12), (48, 16), (55, 20)]) {
      final frame = dashboard(columns: w, lines: h);
      final header = Ansi.strip(frame.rows.first);
      expect(header, contains('V Versions'), reason: header);
      expect(
        hitTest(frame.hitboxes, row: 0, col: header.indexOf('Versions')),
        serverVersionsHitId,
      );
    }
  });

  test('tiny inventory keeps the action on its own row', () {
    for (final width in [24, 34, 48]) {
      final frame = dashboard(
        columns: width,
        lines: 8,
        pending: {'srv-0': 'RESTARTING'},
      );
      expect(Ansi.strip(frame.rows.join('\n')), contains('RESTARTING'));
      expect(frame.rows.map(Ansi.visibleLength), everyElement(width));
    }
  });

  test(
    'running server has an Ice inspector and three full clickable rows per action',
    () {
      final frame = dashboard();
      final raw = frame.rows.join('\n');
      expect(raw, contains(ice.panel));
      expect(raw, contains(ice.canvas));
      expect(raw, contains(ice.primaryButton));
      expect(raw, contains(ice.selectionBar));
      expect(raw, isNot(contains(Ansi.red)));
      final plain = Ansi.strip(raw);
      for (final s in [
        'MULTIPLEXOR',
        'Project Iris',
        '3/20',
        'CPU',
        'latest line',
        '25565',
        '15m',
      ]) {
        expect(plain, contains(s));
      }
      expect(plain, contains(RegExp(r'[\u2801-\u28ff]')));
      for (final id in [actConsoleHitId, actMoreHitId, actStopHitId]) {
        final boxes = frame.hitboxes.where((b) => b.id == id).toList();
        expect(boxes, hasLength(3));
        for (final box in boxes) {
          for (int col = box.colStart; col < box.colEnd; col++) {
            expect(hitTest(frame.hitboxes, row: box.row, col: col), id);
          }
          expect(
            hitTest(frame.hitboxes, row: box.row, col: box.colEnd),
            isNot(id),
          );
        }
        expect(
          dashboard(pressed: id, lines: 48).rows,
          isNot(equals(frame.rows)),
        );
      }
      expect(
        monitorReleaseTarget(
          pressedId: actStopHitId,
          releasedId: actMoreHitId,
          primaryButton: true,
        ),
        isNull,
      );
    },
  );
  test(
    'different regions select, check or set the primary without crossing into the inspector',
    () {
      final f = dashboard();
      final row = f.hitboxes.singleWhere((b) => b.id == 'primary:srv-0').row;
      String? at(int x) => hitTest(f.hitboxes, row: row, col: x);
      expect(at(6), 'server:srv-0');
      final batch = dashboard(checked: {'srv-1'});
      expect(hitTest(batch.hitboxes, row: row, col: 4), 'check:srv-0');
      expect(at(8), 'server:srv-0');
      final primaryCol = Ansi.strip(f.rows[row]).indexOf('◆');
      expect(primaryCol, 112);
      expect(at(primaryCol), 'primary:srv-0');
      expect(at(40), 'server:srv-0');
      expect(at(119), isNull);
      expect(
        f.hitboxes.map((b) => b.id),
        containsAll([
          wsNewHitId,
          wsProjectsHitId,
          commandsHitId,
          shortcutsHitId,
          viewSwitchHitId,
          updateHitId,
          rangeHitId,
        ]),
      );
    },
  );
  test('server rows span the dashboard above the inspector at every width', () {
    for (final (w, h) in [
      (56, 18),
      (65, 18),
      (72, 24),
      (80, 24),
      (120, 36),
      (186, 48),
    ]) {
      for (final remote in [false, true]) {
        final f = dashboard(
          columns: w,
          lines: h,
          remote: remote,
          count: 8,
          firstName: 'iris-東京-example-long-server-dev26',
        );
        final boxes = f.hitboxes.where(
          (b) => b.kind == MonitorHitKind.serverRow,
        );
        final selected = f.hitboxes.singleWhere((b) => b.id == 'server:srv-0');
        final text = Ansi.strip(f.rows[selected.row]);
        expect(text, contains('iris'));
        expect(text, contains('dev26'));
        expect(text, contains('25565'));
        expect(text, contains('running'));
        if (w == 56) expect(text, contains('…'));
        final chart = f.hitboxes.singleWhere((b) => b.id == rangeHitId);
        expect(boxes, isNotEmpty);
        for (final b in boxes) {
          expect(b.row, lessThan(chart.row));
          expect(b.colEnd - b.colStart, greaterThanOrEqualTo(w - 6));
        }
        expect(f.rows.map(Ansi.visibleLength).toSet(), {w});
        expect(f.rows, hasLength(h));
        expect(Ansi.strip(f.rows.join()), contains('Ctrl+K Commands'));
        for (final b in f.hitboxes.where(
          (b) => b.kind == MonitorHitKind.checkbox,
        )) {
          for (int y = b.top; y < b.top + b.height; y++) {
            expect(hitTest(f.hitboxes, row: y, col: b.colEnd - 1), b.id);
          }
        }
      }
    }
    expect(
      dashboard(count: 8, lines: 48).rows.join(),
      contains(ice.alternateRow),
    );
  });

  test('inline tags follow inventory order without extra targets', () {
    final frame = dashboard();
    final rows = frame.rows.map(Ansi.strip).toList();
    expect(frame.hitboxes.where((b) => b.id.startsWith('group:')), isEmpty);
    for (final (index, consumer) in ConsumerProfile.values.indexed) {
      final box = frame.hitboxes.singleWhere(
        (b) => b.id == 'server:srv-$index',
      );
      final tag = '[${consumer.shortName.toUpperCase()}]';
      final col = rows[box.row].indexOf(tag);
      expect(col, greaterThan(0));
      expect(hitTest(frame.hitboxes, row: box.row, col: col), box.id);
      expect(box.row, 4 + index);
    }
    expect(rows.join(), contains('├'));
    expect(rows.join(), contains('┘'));
    final log = rows.indexWhere((line) => line.contains('latest line'));
    expect(rows[log - 1], contains('old'));
    expect(frame.rows[log], contains(ice.alternateRow));
    expect(frame.rows[log - 1], isNot(contains(ice.alternateRow)));
  });
  test('each server is one row with no duplicate inspector or idle log', () {
    for (final h in [18, 24, 36, 48, 70]) {
      for (final focus in [0, 1]) {
        final frame = dashboard(lines: h, focus: focus);
        final text = Ansi.strip(frame.rows.join('\n'));
        expect(RegExp('srv-$focus').allMatches(text), hasLength(1));
        final rows = frame.hitboxes
            .where((b) => b.kind == MonitorHitKind.serverRow)
            .map((b) => b.row)
            .toList();
        expect(rows, hasLength(4));
        expect(rows.last - rows.first, 3);
        for (final y in rows) {
          expect(Ansi.strip(frame.rows[y]), isNot(matches(RegExp('[▸●]'))));
        }
        expect(Ansi.strip(frame.rows[rows.last]), contains('○'));
        expect(text, isNot(contains('stopped')));
        expect(
          frame.hitboxes.map((box) => box.id),
          isNot(contains(actDetailHitId)),
        );
        if (focus == 1) {
          for (final label in [
            'Last session',
            'latest.log',
            'latest line',
            'Locked',
            'Choose Start',
          ]) {
            expect(text, isNot(contains(label)));
          }
        }
      }
    }
  });
  test('SPACE switches between animated and flat across views and sizes', () {
    final layout = MonitorLayout();
    for (final enabled in [true, false, true]) {
      for (final remote in [false, true]) {
        for (final (w, h) in [(56, 18), (120, 36)]) {
          final frame = dashboard(
            columns: w,
            lines: h,
            remote: remote,
            layout: layout,
            count: remote ? 0 : 3,
          );
          expect(frame is NebulaFrame, enabled);
          final hit = frame.hitboxes.singleWhere(
            (b) => b.id == SpaceBackground.id,
          );
          final row = Ansi.strip(frame.rows[hit.row]);
          expect(
            row.substring(hit.colStart, hit.colEnd),
            enabled ? '[x] SPACE' : '[ ] SPACE',
          );
          for (var col = hit.colStart; col < hit.colEnd; col++) {
            expect(
              hitTest(frame.hitboxes, row: hit.row, col: col),
              SpaceBackground.id,
            );
          }
          expect(
            hitTest(frame.hitboxes, row: hit.row, col: row.indexOf('u CHECK')),
            updateHitId,
          );
          expect(frame.rows.map(Ansi.visibleLength).toSet(), {w});
        }
      }
      layout.space.toggle();
    }
    expect(
      dashboard(theme: MonitorTheme.plainAscii()).hitboxes.map((b) => b.id),
      isNot(contains(SpaceBackground.id)),
    );
  });

  test(
    'motion preserves every label and chart cell on local and remote screens',
    () {
      final dots = RegExp(r'[\u2801-\u28ff]');
      for (final (w, h) in [(56, 18), (80, 24), (120, 36), (160, 48)]) {
        for (final (focus, remote) in [
          (0, false),
          (1, false),
          (0, true),
          (1, true),
        ]) {
          final frame =
              dashboard(
                    columns: w,
                    lines: h,
                    focus: focus,
                    remote: remote,
                    wide: true,
                  )
                  as NebulaFrame;
          final original = frame.layer.rows;
          final next = frame.textAt(12).split('\n');
          expect(frame.textAt(0), frame.rows.join('\n'));
          expect(next, hasLength(h));
          expect(next.map(Ansi.visibleLength).toSet(), {w});
          expect(next, isNot(equals(frame.rows)));
          for (int i = 0; i < h; i++) {
            final before = Ansi.strip(original[i]);
            if (dots.hasMatch(before)) {
              expect(next[i], original[i]);
            } else {
              expect(Ansi.strip(next[i]).replaceAll(dots, ' '), before);
            }
          }
        }
      }
      expect(
        dashboard(focus: 1, theme: MonitorTheme.plainAscii()),
        isNot(isA<NebulaFrame>()),
      );
      expect(
        dashboard(focus: 1, interactive: false),
        isNot(isA<NebulaFrame>()),
      );
    },
  );

  test(
    'dust shows through alternating panels but keeps selection and buttons opaque',
    () {
      final rows = [
        for (final bg in [
          ice.canvas,
          ice.panel,
          ice.alternateRow,
          ice.selectionBar,
          ice.primaryButton,
        ])
          ice.surface('Label${' ' * 70}Value', bg),
      ];
      final scene = NebulaLayer(rows, 80, ice).rowsAt(120);
      for (int i = 0; i < 3; i++) {
        expect(
          Ansi.strip(scene[i]),
          matches(RegExp(r'Label  .*[\u2801-\u28ff].*  Value')),
        );
      }
      expect(scene.skip(3), rows.skip(3));
      expect(NebulaLayer(rows, 80, MonitorTheme.plainAscii()).rowsAt(1), rows);
    },
  );

  test('New server keeps three clickable rows and a single bright label', () {
    final f = dashboard(focus: 1);
    final targets = f.hitboxes.where((b) => b.id == wsNewHitId);
    expect(targets, hasLength(3));
    expect(f.rows[1], contains(ice.primaryButton));
    expect(f.rows[0], isNot(contains(ice.primaryButton)));
    expect(Ansi.strip(f.rows[2]).trim(), '─' * 114);
    expect(Ansi.strip(f.rows[3]), contains('Primary'));
  });
  test('one scroll window follows the last server across consumer types', () {
    final frame = dashboard(columns: 80, lines: 24, count: 200, focus: 199);
    final visible = frame.hitboxes.where(
      (b) => b.kind == MonitorHitKind.serverRow,
    );
    expect(visible, hasLength(8));
    expect(visible.last.id, 'server:srv-199');
    expect(Ansi.strip(frame.rows.join()), contains('193-200/200'));
  });
  test(
    'empty, creation, stopped, checked and stale states keep distinct targets',
    () {
      final empty = dashboard(count: 0);
      expect(
        Ansi.strip(empty.rows.join()),
        contains('Create your first server'),
      );
      expect(empty.hitboxes.map((b) => b.id), contains(wsNewHitId));
      expect(empty.hitboxes.map((b) => b.id), isNot(contains(actStopHitId)));
      final stopped = dashboard(focus: 1, error: 'capture failed');
      expect(Ansi.strip(stopped.rows.join()), contains('METRICS STALE'));
      expect(stopped.hitboxes.map((b) => b.id), contains(actMoreHitId));
      expect(stopped.hitboxes.map((b) => b.id), isNot(contains(actStopHitId)));
      final bulk = dashboard(checked: {'srv-0', 'srv-1'});
      expect(
        bulk.hitboxes.map((b) => b.id),
        containsAll([
          bulkStartHitId,
          bulkStopHitId,
          bulkRestartHitId,
          bulkDeleteHitId,
          clearSelectionHitId,
        ]),
      );
      expect(bulk.hitboxes.map((b) => b.id), isNot(contains(actStopHitId)));
    },
  );
  test(
    'a blocked remote remains identifiable with no power or command targets',
    () {
      final f = dashboard(remote: true, blocked: true);
      final text = Ansi.strip(f.rows.join());
      expect(text, contains('BLOCKED: Maintenance'));
      expect(text, contains('play.example.org:25565'));
      final ids = f.hitboxes.map((b) => b.id);
      for (final id in [
        actConsoleHitId,
        actStopHitId,
        actRestartHitId,
        'primary:srv-0',
      ]) {
        expect(ids, isNot(contains(id)));
      }
      expect(ids, containsAll([actMoreHitId, wsConnectHitId]));
    },
  );
  test(
    'deep selections, overlays and wide glyphs fit in all terminal modes',
    () {
      for (final remote in [false, true]) {
        for (final (w, h) in [
          (80, 24),
          (95, 31),
          (104, 34),
          (120, 36),
          (160, 48),
        ]) {
          for (final t in [
            ice,
            MonitorTheme.plain(),
            MonitorTheme.detect(env: {'TERM': 'xterm-256color'}, isTty: true),
          ]) {
            final f = dashboard(
              columns: w,
              lines: h,
              remote: remote,
              focus: 79,
              count: 80,
              wide: true,
              theme: t,
            );
            expect(f.hitboxes.map((b) => b.id), contains('server:srv-79'));
            final overlay = overlayModal(
              base: f,
              modal: const WorkspaceModal(),
              latest: null,
              locked: false,
              isolated: false,
              theme: t,
              columns: w,
              lines: h,
            );
            for (final frame in [f, overlay]) {
              expect(frame.rows, hasLength(h));
              expect(frame.rows.map(Ansi.visibleLength).toSet(), {w});
              if (t.depth == ColorDepth.none) {
                expect(frame.rows.join(), isNot(contains('\x1b')));
              }
              expect(
                frame.hitboxes.every(
                  (b) =>
                      b.row >= 0 &&
                      b.row < h &&
                      b.colStart >= 0 &&
                      b.colStart < b.colEnd &&
                      b.colEnd <= w,
                ),
                isTrue,
              );
            }
          }
        }
      }
    },
  );
  test(
    'stopped selections keep Actions in the footer and return button space to the background',
    () {
      for (final remote in [false, true]) {
        for (final columns in [56, 80, 120]) {
          final frame = dashboard(remote: remote, columns: columns, focus: 1);
          final text = Ansi.strip(frame.rows.join('\n'));
          expect(text, isNot(contains('Start')));
          expect(
            frame.hitboxes.singleWhere((b) => b.id == actMoreHitId).row,
            frame.rows.length - 1,
          );
          expect(
            frame.hitboxes.where((b) => b.kind == MonitorHitKind.serverRow),
            isNotEmpty,
          );
        }
      }
    },
  );
  test('h hides the top list across resizes and provider switches', () {
    final layout = MonitorLayout();
    expect(layout.listHidden, isFalse);
    layout.toggleList();
    for (final remote in [false, true]) {
      for (final w in [72, 79, 80, 120, 186]) {
        final f = dashboard(
          layout: layout,
          remote: remote,
          columns: w,
          lines: 24,
          focus: 2,
        );
        expect(f.rows.map(Ansi.visibleLength).toSet(), {w});
        expect(Ansi.strip(f.rows.first), contains('h Show'));
        expect(Ansi.strip(f.rows.join()), contains('srv-2'));
        expect(
          f.hitboxes.where((b) => b.kind == MonitorHitKind.serverRow),
          isEmpty,
        );
        expect(
          f.hitboxes.map((b) => b.id),
          containsAll([viewSwitchHitId, serverListHitId, actMoreHitId]),
        );
        for (final hit in f.hitboxes) {
          expect(hit.colEnd, lessThanOrEqualTo(w));
          expect(hitTest(f.hitboxes, row: hit.row, col: hit.colStart), hit.id);
        }
      }
    }
    layout.toggleList();
    for (final w in [72, 120]) {
      final f = dashboard(
        layout: layout,
        columns: w,
        lines: 24,
        checked: {'srv-0', 'srv-1'},
      );
      expect(Ansi.strip(f.rows.first), contains('h Hide list'));
      expect(f.hitboxes.where((b) => b.id == serverListHitId), hasLength(1));
      expect(
        f.hitboxes.map((b) => b.id),
        containsAll(['server:srv-0', bulkDeleteHitId]),
      );
      expect(f.rows.map(Ansi.visibleLength).toSet(), {w});
    }
  });

  test(
    'Local and Remote stay fixed and only the inactive label switches views',
    () {
      for (final remote in [false, true]) {
        for (final columns in [76, 120]) {
          final f = dashboard(columns: columns, remote: remote);
          const row = 1;
          final text = Ansi.strip(f.rows[row]);
          expect(text, contains('Local    Remote'));
          expect(text, isNot(contains('Tab')));
          final target = text.indexOf(remote ? 'Local' : 'Remote');
          final current = text.indexOf(remote ? 'Remote' : 'Local');
          expect(hitTest(f.hitboxes, row: row, col: target), viewSwitchHitId);
          expect(hitTest(f.hitboxes, row: row, col: current), isNull);
          expect(
            hitTest(f.hitboxes, row: row, col: text.indexOf('Remote') + 8),
            isNull,
          );
        }
      }
    },
  );

  test(
    'short displays keep controls below the list in all selection states',
    () {
      for (final (w, h) in [
        (56, 18),
        (65, 19),
        (68, 21),
        (80, 24),
        (100, 30),
      ]) {
        for (final remote in [false, true]) {
          for (final count in [0, 1, 3, 4, 20]) {
            final f = dashboard(
              columns: w,
              lines: h,
              remote: remote,
              count: count,
              checked: count > 1 ? {'srv-1'} : {},
              blocked: remote,
              wide: true,
            );
            expect(f.rows, hasLength(h));
            expect(f.rows.map(Ansi.visibleLength).toSet(), {w});
            final actionRow = h - (h >= 26 ? 6 : 5);
            for (final b in f.hitboxes) {
              expect(b.top, greaterThanOrEqualTo(0));
              expect(b.top + b.height, lessThanOrEqualTo(h));
              expect(b.colStart, greaterThanOrEqualTo(0));
              expect(b.colEnd, lessThanOrEqualTo(w));
              if (b.kind == MonitorHitKind.serverRow ||
                  b.kind == MonitorHitKind.rangeChip) {
                expect(b.row, lessThan(actionRow));
              }
            }
            if (remote && count > 0) {
              expect(
                Ansi.strip(f.rows.join()),
                contains('BLOCKED: Maintenance'),
              );
            }
            if (count > 1) {
              expect(Ansi.strip(f.rows[actionRow + 1]), contains('DELETE'));
            }
          }
        }
      }
    },
  );
  test('only populated consumers appear, with a single shared New button', () {
    for (final (w, h) in [(56, 18), (65, 24), (80, 24), (120, 36)]) {
      for (final count in [0, 1, 4, 40]) {
        final f = dashboard(count: count, columns: w, lines: h);
        final text = Ansi.strip(f.rows.join('\n'));
        final buttons = f.hitboxes.where((b) => b.id == wsNewHitId);
        expect(buttons, isNotEmpty);
        expect(buttons.map((b) => b.colStart).toSet(), hasLength(1));
        expect(RegExp(r'\+ +New').allMatches(text), hasLength(1));
        if (count <= 1) {
          expect(text, isNot(contains('Fabric')));
          expect(text, isNot(contains('Forge')));
        }
        for (final b in buttons) {
          expect(hitTest(f.hitboxes, row: b.row, col: b.colStart), wsNewHitId);
          expect(
            hitTest(f.hitboxes, row: b.row, col: b.colEnd - 1),
            wsNewHitId,
          );
        }
      }
    }
  });
  test('plain ASCII, small terminals and text exports stay usable', () {
    final ascii = dashboard(theme: MonitorTheme.plainAscii());
    expect(
      ascii.rows.join().codeUnits.every((unit) => unit >= 32 && unit < 127),
      isTrue,
    );
    for (final (w, h) in [(55, 24), (80, 17), (40, 12), (24, 5)]) {
      final compact = dashboard(columns: w, lines: h);
      final export = dashboard(columns: w, lines: h, interactive: false);
      expect(compact.rows, hasLength(export.rows.length));
      final actions = compact.hitboxes.where((box) => box.id == actMoreHitId);
      for (var i = 0; i < compact.rows.length; i++) {
        if (i == 0 && w >= 38 && h >= 10) {
          expect(Ansi.strip(compact.rows[i]), contains('V Versions'));
          expect(Ansi.strip(export.rows[i]), isNot(contains('V Versions')));
        } else if (actions.any((box) => box.row == i)) {
          expect(Ansi.strip(compact.rows[i]), contains('ACTIONS'));
          expect(Ansi.strip(export.rows[i]), contains('MORE'));
        } else {
          expect(compact.rows[i], export.rows[i]);
        }
      }
    }
    expect(
      Ansi.strip(dashboard(interactive: false).rows.join()),
      contains('PRIMARY'),
    );
  });
}
