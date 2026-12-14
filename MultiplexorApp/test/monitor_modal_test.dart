import 'package:multiplexor/services/monitor/metric_sample.dart';
import 'package:multiplexor/services/monitor/monitor_hitbox.dart';
import 'package:multiplexor/services/monitor/monitor_modal.dart';
import 'package:multiplexor/services/runtime_state.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

/// A theme resolved at truecolor depth, for tests that assert exact escape
/// sequences.
MonitorTheme truecolor() => MonitorTheme.detect(
  env: <String, String>{'COLORTERM': 'truecolor'},
  isTty: true,
);

/// A base frame of recognizable, escape-free rows exactly [columns] wide,
/// carrying one hitbox the overlay is expected to discard.
MonitorFrame baseFrame({int columns = 100, int lines = 30}) => MonitorFrame(
  rows: List<String>.generate(
    lines,
    (int index) =>
        ('base-$index-' * 60).substring(0, columns < 0 ? 0 : columns),
  ),
  hitboxes: const <MonitorHitbox>[
    MonitorHitbox(
      id: 'server:alpha',
      row: 4,
      colStart: 0,
      colEnd: 20,
      kind: MonitorHitKind.serverRow,
    ),
  ],
);

/// A single reading for `alpha` in [state].
MetricSample sample(RuntimeState state) => MetricSample(
  ts: DateTime.utc(2026, 7, 30, 14),
  instance: 'alpha',
  state: state,
  port: 25565,
);

/// Every clickable button id in [frame].
Set<String> buttonIds(MonitorFrame frame) => frame.hitboxes
    .where((MonitorHitbox box) => box.kind == MonitorHitKind.button)
    .map((MonitorHitbox box) => box.id)
    .toSet();

/// The hitbox carrying [id], or null when the overlay emitted none.
MonitorHitbox? boxFor(MonitorFrame frame, String id) {
  for (final MonitorHitbox box in frame.hitboxes) {
    if (box.id == id) {
      return box;
    }
  }
  return null;
}

/// Every row of [frame] with its escapes removed.
List<String> plainRows(MonitorFrame frame) =>
    frame.rows.map(Ansi.strip).toList();

/// The index of the single row of [frame] whose visible text contains [text].
int rowWith(MonitorFrame frame, String text) {
  final List<String> rows = plainRows(frame);
  for (int index = 0; index < rows.length; index++) {
    if (rows[index].contains(text)) {
      return index;
    }
  }
  return -1;
}

/// Renders an instance modal over a default base frame.
MonitorModalFrame instanceOverlay({
  RuntimeState? state = RuntimeState.running,
  bool locked = false,
  bool isolated = false,
  bool remote = false,
  String? operationBlockReason,
  MonitorTheme? theme,
  String? selectedId,
  String? hoveredId,
  String? pressedId,
  int columns = 100,
  int lines = 30,
}) => overlayModal(
  base: baseFrame(columns: columns, lines: lines),
  modal: const InstanceModal('alpha'),
  latest: state == null ? null : sample(state),
  locked: locked,
  isolated: isolated,
  remote: remote,
  operationBlockReason: operationBlockReason,
  theme: theme ?? MonitorTheme.plain(),
  selectedId: selectedId,
  hoveredId: hoveredId,
  pressedId: pressedId,
  columns: columns,
  lines: lines,
);

/// Renders a workspace modal over a default base frame.
MonitorFrame workspaceOverlay({
  bool remote = false,
  MonitorTheme? theme,
  String? selectedId,
  String? hoveredId,
  String? pressedId,
  int columns = 100,
  int lines = 30,
}) => overlayModal(
  base: baseFrame(columns: columns, lines: lines),
  modal: const WorkspaceModal(),
  latest: null,
  locked: false,
  isolated: false,
  remote: remote,
  theme: theme ?? MonitorTheme.plain(),
  selectedId: selectedId,
  hoveredId: hoveredId,
  pressedId: pressedId,
  columns: columns,
  lines: lines,
);

typedef CardBounds = ({int top, int bottom, int left, int right});

CardBounds cardBounds(MonitorFrame frame) {
  final List<MonitorHitbox> card = frame.hitboxes
      .where((MonitorHitbox box) => box.id == modalCardHitId)
      .toList();
  return (
    top: card.first.row,
    bottom: card.last.row,
    left: card.first.colStart,
    right: card.first.colEnd,
  );
}

void main() {
  group('MonitorModalState', () {
    test('an instance modal carries the instance it acts on', () {
      const InstanceModal modal = InstanceModal('alpha');
      expect(modal.instance, 'alpha');
    });

    test('a workspace modal is a constant with no payload', () {
      expect(const WorkspaceModal(), isA<MonitorModalState>());
    });
  });

  group('InstanceModalAction', () {
    test('names every Local and Remote instance action', () {
      expect(InstanceModalAction.values, <InstanceModalAction>[
        InstanceModalAction.start,
        InstanceModalAction.stop,
        InstanceModalAction.restart,
        InstanceModalAction.console,
        InstanceModalAction.pullToLocal,
        InstanceModalAction.profile,
        InstanceModalAction.pushToRemote,
        InstanceModalAction.uploadJar,
        InstanceModalAction.addons,
        InstanceModalAction.backups,
        InstanceModalAction.settings,
        InstanceModalAction.history,
        InstanceModalAction.reinstall,
        InstanceModalAction.setPort,
        InstanceModalAction.makeActive,
        InstanceModalAction.motd,
        InstanceModalAction.lock,
        InstanceModalAction.unlock,
        InstanceModalAction.isolated,
        InstanceModalAction.shared,
        InstanceModalAction.copyDropins,
        InstanceModalAction.folder,
        InstanceModalAction.update,
        InstanceModalAction.factoryReset,
        InstanceModalAction.delete,
      ]);
    });

    test('hit ids are the action name behind the instance-modal prefix', () {
      expect(instanceModalHitPrefix, 'im:');
      expect(instanceModalHitId(InstanceModalAction.setPort), 'im:setPort');
      expect(
        instanceModalHitId(InstanceModalAction.factoryReset),
        'im:factoryReset',
      );
    });

    test('every hit id parses back to the action that emitted it', () {
      for (final InstanceModalAction action in InstanceModalAction.values) {
        expect(
          instanceModalActionForId(instanceModalHitId(action)),
          action,
          reason: action.name,
        );
      }
    });

    test('an id from anywhere else parses to null', () {
      expect(instanceModalActionForId('wm:wipe'), isNull);
      expect(instanceModalActionForId('server:alpha'), isNull);
      expect(instanceModalActionForId('act:start'), isNull);
      expect(instanceModalActionForId('start'), isNull);
      expect(instanceModalActionForId('im:'), isNull);
      expect(instanceModalActionForId('im:bogus'), isNull);
      expect(instanceModalActionForId(''), isNull);
    });
  });

  group('WorkspaceModalAction', () {
    test('names every workspace action including the bar-only new', () {
      expect(WorkspaceModalAction.values, <WorkspaceModalAction>[
        WorkspaceModalAction.projects,
        WorkspaceModalAction.buildTuning,
        WorkspaceModalAction.pullBuilds,
        WorkspaceModalAction.createMany,
        WorkspaceModalAction.startAll,
        WorkspaceModalAction.stopAll,
        WorkspaceModalAction.wipe,
        WorkspaceModalAction.newInstance,
        WorkspaceModalAction.connect,
        WorkspaceModalAction.files,
        WorkspaceModalAction.bulkActions,
        WorkspaceModalAction.diagnostics,
        WorkspaceModalAction.networks,
        WorkspaceModalAction.catalog,
        WorkspaceModalAction.reviewUpdates,
        WorkspaceModalAction.attention,
      ]);
    });

    test('hit ids are the action name behind the workspace-modal prefix', () {
      expect(workspaceModalHitPrefix, 'wm:');
      expect(workspaceModalHitId(WorkspaceModalAction.stopAll), 'wm:stopAll');
    });

    test('every hit id parses back to the action that emitted it', () {
      for (final WorkspaceModalAction action in WorkspaceModalAction.values) {
        expect(
          workspaceModalActionForId(workspaceModalHitId(action)),
          action,
          reason: action.name,
        );
      }
    });

    test('an id from anywhere else parses to null', () {
      expect(workspaceModalActionForId('im:start'), isNull);
      expect(workspaceModalActionForId('ws:new'), isNull);
      expect(workspaceModalActionForId('wipe'), isNull);
      expect(workspaceModalActionForId('wm:'), isNull);
      expect(workspaceModalActionForId('wm:bogus'), isNull);
      expect(workspaceModalActionForId(''), isNull);
    });
  });

  group('modal hotkeys', () {
    test('resolves visible instance actions case-insensitively', () {
      final MonitorFrame stopped = instanceOverlay(state: RuntimeState.stopped);
      expect(modalActionIdForHotkey(stopped.hitboxes, 's'), 'im:start');
      expect(modalActionIdForHotkey(stopped.hitboxes, 'S'), 'im:start');
      expect(modalActionIdForHotkey(stopped.hitboxes, 'p'), 'im:pushToRemote');
      expect(modalActionIdForHotkey(stopped.hitboxes, 'o'), 'im:addons');

      final MonitorFrame running = instanceOverlay();
      expect(modalActionIdForHotkey(running.hitboxes, 's'), 'im:stop');
      expect(modalActionIdForHotkey(running.hitboxes, 'r'), 'im:restart');
    });

    test('does not resolve disabled, unknown, or malformed keys', () {
      final MonitorFrame stopped = instanceOverlay(state: RuntimeState.stopped);
      expect(modalActionIdForHotkey(stopped.hitboxes, 'r'), isNull);
      expect(modalActionIdForHotkey(stopped.hitboxes, 'z'), isNull);
      expect(modalActionIdForHotkey(stopped.hitboxes, ''), isNull);
      expect(modalActionIdForHotkey(stopped.hitboxes, 'ss'), isNull);
    });

    test('Remote cards offer Upload jar on u; Local cards keep Update', () {
      final MonitorFrame remote = instanceOverlay(remote: true);
      final MonitorFrame local = instanceOverlay(state: RuntimeState.stopped);

      expect(plainRows(remote).join('\n'), contains('[u] Upload jar'));
      expect(modalActionIdForHotkey(remote.hitboxes, 'u'), 'im:uploadJar');
      expect(plainRows(local).join('\n'), isNot(contains('Upload jar')));
      expect(modalActionIdForHotkey(local.hitboxes, 'u'), 'im:update');
    });

    test('keeps every visible card hotkey unique', () {
      for (final MonitorFrame frame in <MonitorFrame>[
        instanceOverlay(),
        instanceOverlay(state: RuntimeState.stopped),
        instanceOverlay(state: RuntimeState.stopped, locked: true),
        instanceOverlay(remote: true),
        instanceOverlay(remote: true, state: RuntimeState.stopped),
        workspaceOverlay(),
        workspaceOverlay(remote: true),
      ]) {
        final List<String> keys = frame.hitboxes
            .where(
              (MonitorHitbox hitbox) => hitbox.kind == MonitorHitKind.button,
            )
            .map((MonitorHitbox hitbox) => modalHotkeyForId(hitbox.id)!)
            .toList(growable: false);
        expect(keys.toSet().length, keys.length, reason: keys.join(','));
      }
    });
  });

  group('overlayModal geometry', () {
    test('emits exactly the requested rows and visible columns', () {
      final MonitorFrame frame = instanceOverlay();
      expect(frame.rows.length, 30);
      for (final String row in frame.rows) {
        expect(Ansi.visibleLength(row), 100);
      }
    });

    test('centers the instance card horizontally and vertically', () {
      final MonitorFrame frame = instanceOverlay();
      final CardBounds bounds = cardBounds(frame);
      expect(bounds.left, (100 - (bounds.right - bounds.left)) ~/ 2);
      expect(bounds.top, (30 - (bounds.bottom - bounds.top + 1)) ~/ 2);
      expect(
        plainRows(frame)[bounds.top].substring(bounds.left, bounds.right),
        startsWith('┌─ alpha '),
      );
      expect(plainRows(frame)[bounds.bottom][bounds.left], '└');
      expect(plainRows(frame)[bounds.bottom][bounds.right - 1], '┘');
    });

    test('leaves the base rows above and below the card untouched', () {
      final MonitorFrame base = baseFrame();
      final MonitorFrame frame = overlayModal(
        base: base,
        modal: const InstanceModal('alpha'),
        latest: sample(RuntimeState.running),
        locked: false,
        isolated: false,
        theme: MonitorTheme.plain(),
        columns: 100,
        lines: 30,
      );
      final CardBounds bounds = cardBounds(frame);
      for (final int index in <int>[
        for (int row = 0; row < 30; row++)
          if (row < bounds.top - 1 || row > bounds.bottom + 1) row,
      ]) {
        expect(frame.rows[index], base.rows[index], reason: 'row $index');
      }
    });

    test('keeps the base text on both sides of every card row', () {
      final MonitorFrame base = baseFrame();
      final MonitorFrame frame = instanceOverlay();
      final CardBounds bounds = cardBounds(frame);
      for (int index = bounds.top; index <= bounds.bottom; index++) {
        final String text = Ansi.strip(base.rows[index]);
        expect(
          plainRows(frame)[index].substring(0, bounds.left - 1),
          text.substring(0, bounds.left - 1),
          reason: 'row $index',
        );
        expect(
          plainRows(frame)[index].substring(bounds.right + 1),
          text.substring(bounds.right + 1),
          reason: 'row $index',
        );
      }
    });

    test('clears a one-cell margin around the card', () {
      final MonitorFrame frame = instanceOverlay();
      final CardBounds bounds = cardBounds(frame);
      final List<String> rows = plainRows(frame);
      final String clear = ' ' * (bounds.right - bounds.left + 2);
      expect(
        rows[bounds.top - 1].substring(bounds.left - 1, bounds.right + 1),
        clear,
      );
      expect(
        rows[bounds.bottom + 1].substring(bounds.left - 1, bounds.right + 1),
        clear,
      );
      for (int index = bounds.top; index <= bounds.bottom; index++) {
        expect(rows[index][bounds.left - 1], ' ', reason: 'row $index');
        expect(rows[index][bounds.right], ' ', reason: 'row $index');
      }
    });

    test('color cards dim the surrounding workspace', () {
      final MonitorTheme theme = truecolor();
      final MonitorFrame frame = instanceOverlay(
        theme: theme,
        columns: 140,
        lines: 46,
      );
      final CardBounds bounds = cardBounds(frame);
      expect(frame.rows.first, startsWith(theme.canvas));
      expect(plainRows(frame).join(), contains('base-'));
      expect(frame.rows.join(), contains(Ansi.fgRgb(63, 78, 90)));
      expect(frame.rows[bounds.top], startsWith(theme.canvas));
      expect(frame.rows[bounds.top], contains(theme.panel));
    });

    test(
      'the local action card labels the consumer and keeps disabled cells inert',
      () {
        final theme = truecolor();
        for (final (w, h) in [(56, 18), (80, 24), (120, 36)]) {
          final frame = overlayModal(
            base: baseFrame(columns: w, lines: h),
            modal: const InstanceModal('plugin/paper-26.3'),
            latest: sample(RuntimeState.stopped),
            locked: false,
            isolated: false,
            theme: theme,
            columns: w,
            lines: h,
          );
          final text = plainRows(frame).join();
          expect(text, contains('Plugins  /  paper-26.3'));
          expect(frame.rows.join(), contains(Ansi.fgRgb(63, 78, 90)));
          expect(frame.rows, hasLength(h));
          expect(frame.rows.map(Ansi.visibleLength).toSet(), {w});
          expect(buttonIds(frame), isNot(contains('im:restart')));
          for (final b in frame.hitboxes.where(
            (b) => b.kind == MonitorHitKind.button,
          )) {
            expect(hitTest(frame.hitboxes, row: b.top, col: b.colStart), b.id);
            expect(
              hitTest(
                frame.hitboxes,
                row: b.top + b.height - 1,
                col: b.colEnd - 1,
              ),
              b.id,
            );
            expect(
              plainRows(frame)[b.row].substring(b.colStart, b.colEnd).trim(),
              isNotEmpty,
            );
          }
        }
      },
    );

    test('sizes the card to its action grid', () {
      final CardBounds roomy = cardBounds(instanceOverlay(columns: 100));
      final CardBounds wide = cardBounds(instanceOverlay(columns: 300));
      expect(wide.right - wide.left, roomy.right - roomy.left);
      expect(wide.right - wide.left, lessThanOrEqualTo(84));
      final CardBounds narrow = cardBounds(instanceOverlay(columns: 80));
      expect(narrow.right - narrow.left, lessThan(roomy.right - roomy.left));
    });

    test('lines the grid columns up across every section', () {
      final MonitorFrame frame = instanceOverlay();
      expect(
        boxFor(frame, 'im:restart')!.colStart,
        boxFor(frame, 'im:settings')!.colStart,
      );
      expect(
        boxFor(frame, 'im:stop')!.colStart,
        boxFor(frame, 'im:backups')!.colStart,
      );
    });

    test('labels its action groups and leads with the server readings', () {
      final MonitorFrame frame = instanceOverlay();
      final CardBounds bounds = cardBounds(frame);
      expect(plainRows(frame)[bounds.top + 1], contains('port 25565'));
      for (final String heading in <String>[
        'RUN',
        'CONFIGURE',
        'FILES',
        'DANGER',
      ]) {
        expect(rowWith(frame, '── $heading ─'), greaterThan(bounds.top));
      }
      expect(plainRows(frame).join('\n'), contains('[d] Details'));
    });

    test('inlays the esc hint in the bottom border', () {
      final MonitorFrame frame = instanceOverlay();
      final CardBounds bounds = cardBounds(frame);
      expect(rowWith(frame, 'esc closes'), bounds.bottom);
      expect(plainRows(frame)[bounds.bottom], contains('└─ enter select'));
    });

    test('badges the instance card with the sampled state', () {
      final MonitorFrame frame = instanceOverlay(state: RuntimeState.stopped);
      expect(plainRows(frame)[cardBounds(frame).top], contains('stopped'));
    });

    test('badges an unsampled instance as having no data', () {
      final MonitorFrame frame = instanceOverlay(state: null);
      expect(plainRows(frame)[cardBounds(frame).top], contains('no data'));
    });

    test('centers the workspace card over its own smaller height', () {
      final MonitorFrame frame = workspaceOverlay();
      final CardBounds bounds = cardBounds(frame);
      expect(bounds.top, (30 - (bounds.bottom - bounds.top + 1)) ~/ 2);
      expect(
        plainRows(frame)[bounds.top].substring(bounds.left, bounds.right),
        startsWith('┌─ WORKSPACE'),
      );
      expect(plainRows(frame)[bounds.bottom][bounds.right - 1], '┘');
      expect(rowWith(frame, 'esc closes'), bounds.bottom);
    });
  });

  group('overlayModal hitboxes', () {
    test('lays a full-width scrim over every row of the frame', () {
      final MonitorFrame frame = instanceOverlay();
      final List<MonitorHitbox> scrim = frame.hitboxes
          .where((MonitorHitbox box) => box.id == modalScrimHitId)
          .toList();
      expect(scrim.length, 30);
      expect(scrim.map((MonitorHitbox box) => box.row).toSet(), <int>{
        for (int index = 0; index < 30; index++) index,
      });
      for (final MonitorHitbox box in scrim) {
        expect(box.id, modalScrimHitId);
        expect(box.colStart, 0);
        expect(box.colEnd, 100);
      }
    });

    test('discards every hitbox the base frame carried', () {
      final MonitorFrame frame = instanceOverlay();
      expect(boxFor(frame, 'server:alpha'), isNull);
    });

    test('hit-tests a point outside the card as the scrim', () {
      final MonitorFrame frame = instanceOverlay();
      expect(hitTest(frame.hitboxes, row: 0, col: 0), modalScrimHitId);
      expect(hitTest(frame.hitboxes, row: 29, col: 99), modalScrimHitId);
      expect(hitTest(frame.hitboxes, row: 11, col: 5), modalScrimHitId);
    });

    test('hit-tests a card button as the button, not the scrim beneath', () {
      final MonitorFrame frame = instanceOverlay();
      final MonitorHitbox stop = boxFor(frame, 'im:stop')!;
      expect(
        hitTest(frame.hitboxes, row: stop.row, col: stop.colStart),
        'im:stop',
      );
      expect(
        hitTest(frame.hitboxes, row: stop.row, col: stop.colEnd - 1),
        'im:stop',
      );
      expect(
        hitTest(frame.hitboxes, row: stop.row, col: stop.colEnd),
        isNot('im:stop'),
      );
    });

    test('hit-tests Local push and Remote pull as complete buttons', () {
      final MonitorFrame local = instanceOverlay(state: RuntimeState.stopped);
      final MonitorHitbox push = boxFor(local, 'im:pushToRemote')!;
      expect(
        hitTest(local.hitboxes, row: push.row, col: push.colStart),
        'im:pushToRemote',
      );
      expect(
        hitTest(local.hitboxes, row: push.row, col: push.colEnd - 1),
        'im:pushToRemote',
      );

      final MonitorFrame remote = instanceOverlay(
        remote: true,
        state: RuntimeState.stopped,
      );
      final MonitorHitbox pull = boxFor(remote, 'im:pullToLocal')!;
      expect(
        hitTest(remote.hitboxes, row: pull.row, col: pull.colStart),
        'im:pullToLocal',
      );
      expect(
        hitTest(remote.hitboxes, row: pull.row, col: pull.colEnd - 1),
        'im:pullToLocal',
      );
    });

    test('offsets button spans by the card left edge and its border', () {
      final MonitorFrame frame = instanceOverlay();
      final MonitorHitbox stop = boxFor(frame, 'im:stop')!;
      final left = cardBounds(frame).left;
      // The border and padding take two columns on each side.
      expect(stop.row, rowWith(frame, '── RUN ') + 2);
      expect(stop.row, rowWith(frame, '[s] Stop'));
      expect(stop.colStart, left + 2);
      expect(stop.colEnd - stop.colStart, 19);
      final MonitorHitbox restart = boxFor(frame, 'im:restart')!;
      expect(restart.row, stop.row);
      expect(restart.colStart, stop.colEnd + 2);
      expect(restart.colEnd - restart.colStart, 14);
    });

    test('emits scrim, then card, then buttons so the topmost layer wins', () {
      final MonitorFrame frame = instanceOverlay();
      final int lastScrim = frame.hitboxes.lastIndexWhere(
        (MonitorHitbox box) => box.id == modalScrimHitId,
      );
      final int firstCard = frame.hitboxes.indexWhere(
        (MonitorHitbox box) => box.id == modalCardHitId,
      );
      final int lastCard = frame.hitboxes.lastIndexWhere(
        (MonitorHitbox box) => box.id == modalCardHitId,
      );
      final int firstButton = frame.hitboxes.indexWhere(
        (MonitorHitbox box) => box.kind == MonitorHitKind.button,
      );
      expect(firstCard, greaterThan(lastScrim));
      expect(firstButton, greaterThan(lastCard));
    });

    test('covers the card rectangle with a no-op card hitbox', () {
      final MonitorFrame frame = instanceOverlay();
      final List<MonitorHitbox> cardBoxes = frame.hitboxes
          .where((MonitorHitbox box) => box.id == modalCardHitId)
          .toList();
      final int topBorder = rowWith(frame, '┌─ alpha ');
      final int bottomBorder = rowWith(frame, '└');
      expect(cardBoxes.length, bottomBorder - topBorder + 1);
      for (final MonitorHitbox box in cardBoxes) {
        expect(box.kind, MonitorHitKind.modalScrim);
        expect(box.colStart, plainRows(frame)[topBorder].indexOf('┌'));
        expect(box.colEnd, plainRows(frame)[topBorder].indexOf('┐') + 1);
      }
      expect(cardBoxes.map((MonitorHitbox box) => box.row).toSet(), <int>{
        for (int index = topBorder; index <= bottomBorder; index++) index,
      });
    });

    test('hit-tests the card border, title and padding as the card', () {
      final MonitorFrame frame = instanceOverlay();
      final CardBounds bounds = cardBounds(frame);
      final MonitorHitbox stop = boxFor(frame, 'im:stop')!;
      expect(
        hitTest(frame.hitboxes, row: bounds.top, col: bounds.left),
        modalCardHitId,
      );
      expect(
        hitTest(frame.hitboxes, row: bounds.top, col: bounds.left + 4),
        modalCardHitId,
      );
      expect(
        hitTest(frame.hitboxes, row: stop.row, col: bounds.left + 1),
        modalCardHitId,
      );
      expect(
        hitTest(frame.hitboxes, row: stop.row, col: stop.colEnd),
        modalCardHitId,
      );
      expect(
        hitTest(frame.hitboxes, row: bounds.bottom, col: bounds.right - 1),
        modalCardHitId,
      );
    });

    test('hit-tests just past the card edges as the scrim', () {
      final MonitorFrame frame = instanceOverlay();
      final CardBounds bounds = cardBounds(frame);
      expect(
        hitTest(frame.hitboxes, row: bounds.top, col: bounds.left - 1),
        modalScrimHitId,
      );
      expect(
        hitTest(frame.hitboxes, row: bounds.top, col: bounds.right),
        modalScrimHitId,
      );
      expect(
        hitTest(frame.hitboxes, row: bounds.top - 1, col: bounds.left + 10),
        modalScrimHitId,
      );
      expect(
        hitTest(frame.hitboxes, row: bounds.bottom + 1, col: bounds.left + 10),
        modalScrimHitId,
      );
    });
  });

  group('modal keyboard navigation', () {
    test('moves horizontally within a row and clamps at its edges', () {
      final MonitorFrame frame = instanceOverlay();
      expect(
        moveModalSelection(frame.hitboxes, 'im:stop', ModalMove.right),
        'im:restart',
      );
      expect(
        moveModalSelection(frame.hitboxes, 'im:restart', ModalMove.left),
        'im:stop',
      );
      expect(
        moveModalSelection(frame.hitboxes, 'im:stop', ModalMove.left),
        'im:stop',
      );
    });

    test('moves vertically to the closest button on the nearest row', () {
      final MonitorFrame frame = instanceOverlay();
      // Addons is dimmed while running, so down from Stop lands on its
      // nearest neighbour; columns line up, so Restart lands straight down.
      expect(
        moveModalSelection(frame.hitboxes, 'im:stop', ModalMove.down),
        'im:settings',
      );
      expect(
        moveModalSelection(frame.hitboxes, 'im:restart', ModalMove.down),
        'im:settings',
      );
      expect(
        moveModalSelection(frame.hitboxes, 'im:motd', ModalMove.up),
        actDetailHitId,
      );
    });

    test('skips disabled buttons and recovers a missing selection', () {
      final MonitorFrame frame = instanceOverlay(state: RuntimeState.stopped);
      expect(
        moveModalSelection(frame.hitboxes, 'im:start', ModalMove.right),
        actDetailHitId,
      );
      expect(
        moveModalSelection(frame.hitboxes, 'im:start', ModalMove.down),
        'im:addons',
      );
      expect(
        moveModalSelection(frame.hitboxes, 'missing', ModalMove.down),
        'im:addons',
      );
    });

    test('a press on the card or scrim keeps the focused button marked', () {
      for (final String hovered in <String>[modalScrimHitId, modalCardHitId]) {
        final List<String> rows = instanceOverlay(
          selectedId: 'im:restart',
          hoveredId: hovered,
        ).rows.map(Ansi.strip).toList();
        expect(
          rows.where((String row) => row.contains('▸')),
          hasLength(1),
          reason: 'hovering $hovered',
        );
      }
    });

    test('returns null when a modal has no enabled button hitboxes', () {
      expect(
        moveModalSelection(const <MonitorHitbox>[], null, ModalMove.down),
        isNull,
      );
    });
  });

  group('overlayModal instance actions', () {
    test('offers addons only for stopped Local instances', () {
      final MonitorFrame stopped = instanceOverlay(state: RuntimeState.stopped);
      expect(buttonIds(stopped), contains('im:addons'));
      expect(plainRows(stopped).join('\n'), contains('[o] Addons'));
      final MonitorHitbox addons = boxFor(stopped, 'im:addons')!;
      expect(
        hitTest(stopped.hitboxes, row: addons.row, col: addons.colStart),
        'im:addons',
      );

      for (final RuntimeState state in RuntimeState.values) {
        if (state != RuntimeState.stopped) {
          final MonitorFrame live = instanceOverlay(state: state);
          expect(
            buttonIds(live),
            isNot(contains('im:addons')),
            reason: state.name,
          );
          expect(modalActionIdForHotkey(live.hitboxes, 'o'), isNull);
          expect(plainRows(live).join('\n'), contains('[o] Addons'));
        }
        final MonitorFrame remote = instanceOverlay(remote: true, state: state);
        expect(
          buttonIds(remote),
          isNot(contains('im:addons')),
          reason: state.name,
        );
        expect(plainRows(remote).join('\n'), isNot(contains('Addons')));
      }
    });

    test('blocks runtime controls but keeps remote management available', () {
      final MonitorFrame frame = instanceOverlay(
        remote: true,
        operationBlockReason: 'node is under maintenance',
      );
      final String text = plainRows(frame).join('\n');

      expect(text, contains('BLOCKED'));
      expect(text, contains('node is under maintenance'));
      expect(text, contains('[s] Stop'));
      expect(text, contains('[r] Restart'));
      expect(text, contains('[c] Console'));
      expect(
        buttonIds(frame),
        isNot(containsAll(<String>['im:stop', 'im:restart', 'im:console'])),
      );
      expect(
        buttonIds(frame),
        containsAll(<String>[
          'im:settings',
          'im:history',
          'im:folder',
          'im:reinstall',
          'im:delete',
        ]),
      );
    });

    test(
      'offers remote lifecycle, history, settings, and local drive access',
      () {
        final MonitorFrame frame = instanceOverlay(remote: true);
        expect(
          buttonIds(frame),
          containsAll(<String>[
            'im:stop',
            'im:restart',
            'im:console',
            'im:settings',
            'im:history',
            'im:folder',
            'im:reinstall',
            'im:delete',
          ]),
        );
        final String text = plainRows(frame).join('\n');
        for (final String label in <String>[
          '[e] Settings',
          '[h] History',
          '[p] Pull to local',
          '[f] Open folder',
          '[n] Reinstall',
          '[Del] Delete',
        ]) {
          expect(text, contains(label));
        }
        expect(buttonIds(frame), isNot(contains('im:pullToLocal')));
      },
    );

    test('keeps remote settings, history and destruction while stopped', () {
      final Set<String> ids = buttonIds(
        instanceOverlay(remote: true, state: RuntimeState.stopped),
      );
      expect(ids, contains('im:start'));
      expect(ids, isNot(contains('im:console')));
      expect(
        ids,
        containsAll(<String>[
          'im:settings',
          'im:profile',
          'im:history',
          'im:pullToLocal',
          'im:folder',
          'im:reinstall',
          'im:delete',
        ]),
      );
    });

    test('withholds Remote pull while stopped operations are blocked', () {
      final MonitorFrame frame = instanceOverlay(
        remote: true,
        state: RuntimeState.stopped,
        operationBlockReason: 'server installation is incomplete',
      );

      expect(buttonIds(frame), isNot(contains('im:pullToLocal')));
      expect(plainRows(frame).join('\n'), contains('[p] Pull to local'));
    });

    test('withholds Remote pull from every sampled live state', () {
      for (final RuntimeState state in <RuntimeState>[
        RuntimeState.running,
        RuntimeState.starting,
        RuntimeState.stopping,
        RuntimeState.restarting,
      ]) {
        final MonitorFrame frame = instanceOverlay(remote: true, state: state);
        expect(
          buttonIds(frame),
          isNot(contains('im:pullToLocal')),
          reason: state.name,
        );
        expect(
          plainRows(frame).join('\n'),
          contains('[p] Pull to local'),
          reason: state.name,
        );
      }
    });

    test('offers stop, restart and console while the instance runs', () {
      final Set<String> ids = buttonIds(instanceOverlay());
      expect(ids, containsAll(<String>['im:stop', 'im:restart', 'im:console']));
      expect(ids, isNot(contains('im:start')));
    });

    test('withholds push, update, factory reset and delete while it runs', () {
      final Set<String> ids = buttonIds(instanceOverlay());
      expect(ids, isNot(contains('im:pushToRemote')));
      expect(ids, isNot(contains('im:update')));
      expect(ids, isNot(contains('im:factoryReset')));
      expect(ids, isNot(contains('im:delete')));
    });

    test(
      'offers push, start, update, factory reset and delete when stopped',
      () {
        final Set<String> ids = buttonIds(
          instanceOverlay(state: RuntimeState.stopped),
        );
        expect(
          ids,
          containsAll(<String>[
            'im:start',
            'im:pushToRemote',
            'im:update',
            'im:factoryReset',
            'im:delete',
          ]),
        );
      },
    );

    test('withholds restart and console when stopped', () {
      final Set<String> ids = buttonIds(
        instanceOverlay(state: RuntimeState.stopped),
      );
      expect(ids, isNot(contains('im:restart')));
      expect(ids, isNot(contains('im:console')));
      expect(ids, isNot(contains('im:stop')));
    });

    test('still renders the disabled chips it withholds', () {
      final List<String> rows = plainRows(
        instanceOverlay(state: RuntimeState.stopped),
      );
      expect(rows.join('\n'), contains('[r] Restart'));
      expect(rows.join('\n'), contains('[c] Console'));
    });

    test('treats a mid-flight state as live, not stopped', () {
      for (final RuntimeState state in <RuntimeState>[
        RuntimeState.starting,
        RuntimeState.stopping,
        RuntimeState.restarting,
      ]) {
        final Set<String> ids = buttonIds(instanceOverlay(state: state));
        expect(ids, contains('im:stop'), reason: state.name);
        expect(ids, isNot(contains('im:start')), reason: state.name);
      }
    });

    test('treats an unsampled instance as stopped', () {
      final Set<String> ids = buttonIds(instanceOverlay(state: null));
      expect(ids, contains('im:start'));
      expect(ids, isNot(contains('im:stop')));
    });

    test('offers unlock and no destructive action while locked', () {
      final Set<String> ids = buttonIds(
        instanceOverlay(state: RuntimeState.stopped, locked: true),
      );
      expect(ids, contains('im:unlock'));
      expect(ids, isNot(contains('im:lock')));
      expect(ids, isNot(contains('im:factoryReset')));
      expect(ids, isNot(contains('im:delete')));
    });

    test('offers lock while unlocked', () {
      final Set<String> ids = buttonIds(
        instanceOverlay(state: RuntimeState.stopped),
      );
      expect(ids, contains('im:lock'));
      expect(ids, isNot(contains('im:unlock')));
    });

    test(
      'offers share on an isolated instance and isolate on a shared one',
      () {
        final MonitorFrame isolatedFrame = instanceOverlay(isolated: true);
        expect(buttonIds(isolatedFrame), contains('im:shared'));
        expect(buttonIds(isolatedFrame), isNot(contains('im:isolated')));
        expect(buttonIds(isolatedFrame), contains('im:copyDropins'));
        expect(plainRows(isolatedFrame).join('\n'), contains('[i] Share'));
        expect(
          plainRows(isolatedFrame).join('\n'),
          contains('[y] Copy drop-ins'),
        );

        final MonitorFrame sharedFrame = instanceOverlay();
        expect(buttonIds(sharedFrame), contains('im:isolated'));
        expect(buttonIds(sharedFrame), isNot(contains('im:shared')));
        expect(buttonIds(sharedFrame), isNot(contains('im:copyDropins')));
        expect(plainRows(sharedFrame).join('\n'), contains('[i] Isolate'));
      },
    );

    test('always offers set port, make active, motd and folder', () {
      for (final MonitorFrame frame in <MonitorFrame>[
        instanceOverlay(),
        instanceOverlay(state: RuntimeState.stopped),
        instanceOverlay(state: RuntimeState.stopped, locked: true),
        instanceOverlay(state: null),
      ]) {
        expect(
          buttonIds(frame),
          containsAll(<String>[
            'im:setPort',
            'im:makeActive',
            'im:motd',
            'im:folder',
          ]),
        );
      }
    });
  });

  group('overlayModal workspace actions', () {
    test('offers workspace actions including project builds', () {
      expect(buttonIds(workspaceOverlay()), <String>{
        'wm:projects',
        'wm:diagnostics',
        'wm:buildTuning',
        'wm:pullBuilds',
        'wm:catalog',
        'wm:reviewUpdates',
        'wm:createMany',
        'wm:startAll',
        'wm:stopAll',
        'wm:wipe',
      });
    });

    test('never puts the bar-only new instance action on the card', () {
      final MonitorFrame frame = workspaceOverlay();
      expect(buttonIds(frame), isNot(contains('wm:newInstance')));
      expect(plainRows(frame).join('\n'), isNot(contains('New')));
    });

    test(
      'offers account, files, create-many, bulk actions and Projects remotely',
      () {
        final MonitorFrame frame = workspaceOverlay(remote: true);
        expect(buttonIds(frame), <String>{
          'wm:connect',
          'wm:files',
          'wm:createMany',
          'wm:bulkActions',
          'wm:projects',
        });
        final String text = plainRows(frame).join('\n');
        expect(text, contains('[c] Connection'));
        expect(text, contains('[f] Files'));
        expect(text, contains('[m] Create many'));
        expect(text, contains('[b] Bulk actions'));
        expect(text, contains('[j] Projects'));
      },
    );
  });

  group('overlayModal tones', () {
    test('paints the destructive instance chips in the danger tone', () {
      final MonitorTheme theme = truecolor();
      final MonitorFrame frame = instanceOverlay(
        state: RuntimeState.stopped,
        theme: theme,
      );
      final int row = rowWith(frame, 'Factory reset');
      expect(row, greaterThan(0));
      expect(
        frame.rows[row],
        contains(theme.paint('Factory reset', theme.danger)),
      );
      expect(frame.rows[row], contains(theme.paint('Delete', theme.danger)));
    });

    test('paints the workspace wipe chip in the danger tone', () {
      final MonitorTheme theme = truecolor();
      final MonitorFrame frame = workspaceOverlay(theme: theme);
      final int row = rowWith(frame, 'Wipe');
      expect(row, greaterThan(0));
      expect(frame.rows[row], contains(theme.paint('Wipe', theme.danger)));
    });

    test('puts only the hovered cell on the selection bar', () {
      final MonitorTheme theme = truecolor();
      final MonitorFrame frame = instanceOverlay(
        theme: theme,
        hoveredId: 'im:stop',
      );
      final int hovered = rowWith(frame, 'Stop');
      final box = boxFor(frame, 'im:stop')!;
      expect(box.height, greaterThan(1));
      final String row = frame.rows[hovered];
      expect(
        Ansi.strip(row.substring(row.indexOf(theme.selectionBar))),
        startsWith('▸ s   Stop'),
      );
      for (int index = 0; index < frame.rows.length; index++) {
        if (index >= box.top && index < box.top + box.height) {
          expect(frame.rows[index], contains(theme.selectionBar));
          expect(
            hitTest(frame.hitboxes, row: index, col: box.colStart),
            box.id,
          );
          continue;
        }
        expect(
          frame.rows[index],
          isNot(contains(theme.selectionBar)),
          reason: 'row $index',
        );
      }
    });

    test('puts the keyboard-selected cell on the selection bar', () {
      final MonitorTheme theme = truecolor();
      final MonitorFrame frame = instanceOverlay(
        theme: theme,
        selectedId: 'im:restart',
      );
      final String row = frame.rows[rowWith(frame, 'Restart')];
      expect(
        Ansi.strip(row.substring(row.indexOf(theme.selectionBar))),
        startsWith('▸ r   Restart'),
      );
      expect(plainRows(frame).join('\n'), isNot(contains('▸ s   Stop')));
    });

    test('paints the pressed chip in the uniform press flash', () {
      final MonitorTheme theme = truecolor();
      final MonitorFrame frame = instanceOverlay(
        state: RuntimeState.stopped,
        theme: theme,
        pressedId: 'im:delete',
      );
      final int row = rowWith(frame, 'Delete');
      expect(frame.rows[row], contains('${theme.bold}${theme.textStrong}'));
    });

    test('emits zero escape bytes under a colorless theme', () {
      for (final MonitorFrame frame in <MonitorFrame>[
        instanceOverlay(state: RuntimeState.stopped, hoveredId: 'im:delete'),
        workspaceOverlay(pressedId: 'wm:wipe'),
      ]) {
        for (final String row in frame.rows) {
          expect(Ansi.strip(row), row);
        }
      }
    });
  });

  group('overlayModal clamping', () {
    test('narrows the card to eight columns short of the frame', () {
      final MonitorFrame frame = instanceOverlay(columns: 50);
      // 50 - 8 = 42 wide, centered at column 4.
      expect(
        plainRows(frame)[cardBounds(frame).top].substring(4, 46),
        startsWith('┌─ alpha '),
      );
      expect(plainRows(frame)[cardBounds(frame).bottom][45], '┘');
      for (final String row in frame.rows) {
        expect(Ansi.visibleLength(row), 50);
      }
    });

    test('spends the whole frame width when the inset card is too narrow', () {
      final MonitorFrame frame = instanceOverlay(columns: 28);
      expect(rowWith(frame, '┌─ alpha '), isNonNegative);
      expect(plainRows(frame)[rowWith(frame, '┌─ alpha ')], startsWith('┌'));
      for (final String row in frame.rows) {
        expect(Ansi.visibleLength(row), 28);
      }
    });

    test('keeps every destructive action at forty columns', () {
      final MonitorFrame frame = instanceOverlay(
        state: RuntimeState.stopped,
        columns: 40,
      );
      final String text = plainRows(frame).join('\n');
      expect(text, contains('[x] Factory reset'));
      expect(text, contains('[Del] Delete'));
      expect(
        buttonIds(frame),
        containsAll(<String>['im:factoryReset', 'im:delete']),
      );
    });

    test('keeps every action and its hotkey in a narrow card', () {
      // Cells stack into a single column, so even 35 columns fits every
      // action whole with its key.
      final MonitorFrame frame = instanceOverlay(
        state: RuntimeState.stopped,
        columns: 35,
      );
      expect(Ansi.visibleLength(frame.rows[10]), 35);
      expect(buttonIds(frame), <String>{
        'im:start',
        actDetailHitId,
        'im:setPort',
        'im:pushToRemote',
        'im:addons',
        'im:backups',
        'im:settings',
        'im:makeActive',
        'im:motd',
        'im:lock',
        'im:isolated',
        'im:folder',
        'im:update',
        'im:factoryReset',
        'im:delete',
      });
      for (final String label in <String>[
        '[s] Start',
        '[r] Restart',
        '[c] Console',
        '[t] Set port',
        '[p] Push to remote',
        '[o] Addons',
        '[a] Make active',
        '[m] MOTD',
        '[l] Lock',
        '[i] Isolate',
        '[f] Folder',
        '[u] Update',
        '[x] Factory reset',
        '[Del] Delete',
      ]) {
        expect(plainRows(frame).join('\n'), contains(label), reason: label);
      }
    });

    test('renders every workspace chip at the content floor', () {
      // Build & tuning, the widest workspace cell, needs 20 columns.
      final MonitorFrame frame = workspaceOverlay(columns: 41);
      expect(Ansi.visibleLength(frame.rows[12]), 41);
      expect(buttonIds(frame), <String>{
        'wm:projects',
        'wm:diagnostics',
        'wm:buildTuning',
        'wm:pullBuilds',
        'wm:catalog',
        'wm:reviewUpdates',
        'wm:createMany',
        'wm:startAll',
        'wm:stopAll',
        'wm:wipe',
      });
    });

    test('keeps transfer actions usable in a 24-column modal', () {
      final MonitorFrame local = instanceOverlay(
        state: RuntimeState.stopped,
        columns: 24,
      );
      expect(buttonIds(local), contains('im:pushToRemote'));
      expect(plainRows(local).join('\n'), contains('[p] Push to remote'));
      expect(buttonIds(local), contains('im:addons'));
      expect(plainRows(local).join('\n'), contains('[o] Addons'));

      final MonitorFrame remote = instanceOverlay(
        remote: true,
        state: RuntimeState.stopped,
        columns: 24,
      );
      expect(buttonIds(remote), contains('im:pullToLocal'));
      expect(plainRows(remote).join('\n'), contains('[p] Pull to local'));
    });

    test('drops headings, then button rows from the bottom, when short', () {
      final MonitorFrame frame = instanceOverlay(lines: 5);
      expect(frame.rows.length, 5);
      expect(rowWith(frame, '── RUN '), -1);
      expect(
        buttonIds(frame),
        containsAll(<String>['im:stop', 'im:restart', 'im:settings']),
      );
      expect(buttonIds(frame), isNot(contains('im:folder')));
      expect(rowWith(frame, 'esc closes'), 4);
    });

    test('arrow keys reveal every enabled action on a 24 by 5 terminal', () {
      String? selected;
      final visited = <String>{};
      final all = buttonIds(instanceOverlay(columns: 24, lines: 60));
      while (true) {
        final frame = instanceOverlay(
          columns: 24,
          lines: 5,
          selectedId: selected,
        );
        selected ??= frame.keyboardGrid.first.id;
        expect(buttonIds(frame), contains(selected));
        visited.add(selected);
        final next = moveModalSelection(
          frame.keyboardGrid,
          selected,
          ModalMove.down,
        );
        if (next == selected) break;
        selected = next;
      }
      expect(visited, all);
    });

    test('keeps the first button row and the hint at the smallest height', () {
      final MonitorFrame frame = instanceOverlay(lines: 3);
      expect(frame.rows.length, 3);
      expect(buttonIds(frame), contains('im:stop'));
      expect(buttonIds(frame), isNot(contains('im:settings')));
      expect(rowWith(frame, 'esc closes'), 2);
    });

    test('holds the frame invariants at absurd sizes', () {
      for (final List<int> size in <List<int>>[
        <int>[1, 1],
        <int>[2, 2],
        <int>[10, 3],
        <int>[80, 24],
      ]) {
        final MonitorFrame frame = instanceOverlay(
          columns: size[0],
          lines: size[1],
        );
        expect(frame.rows.length, size[1], reason: '${size[0]}x${size[1]}');
        for (final String row in frame.rows) {
          expect(
            Ansi.visibleLength(row),
            size[0],
            reason: '${size[0]}x${size[1]}',
          );
        }
        for (final MonitorHitbox box in frame.hitboxes) {
          expect(box.row, lessThan(size[1]));
          expect(box.colEnd, lessThanOrEqualTo(size[0]));
        }
      }
    });
  });
}
