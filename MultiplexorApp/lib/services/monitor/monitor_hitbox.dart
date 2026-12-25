/// Hitbox model for the interactive monitor dashboard: a rendered frame
/// (rows of text) paired with the clickable regions layered over it.
///
/// Everything in this library is pure: no clock reads, no IO, no mutation.
library;

import '../../utils/terminal/term_events.dart';
import '../app_header.dart';

/// The kind of interactive region a [MonitorHitbox] represents.
enum MonitorHitKind {
  serverRow,
  listArea,
  checkbox,
  button,
  chart,
  console,
  rangeChip,
  modalScrim,
}

/// The id prefix every [MonitorHitKind.serverRow] hitbox carries: the id is
/// `server:<instance>`. Both the builder that emits the hitbox and the
/// screen that reads it back name the prefix from here, so the two can never
/// drift apart on the spelling.
const String serverHitPrefix = 'server:';

const String serverCheckHitPrefix = 'check:';
const String primaryHitPrefix = 'primary:';
const String selectAllHitId = 'selection:all';
const String clearSelectionHitId = 'selection:clear';
const String bulkStartHitId = 'bulk:start';
const String bulkStopHitId = 'bulk:stop';
const String bulkRestartHitId = 'bulk:restart';
const String bulkDeleteHitId = 'bulk:delete';
const String bulkMoreHitId = 'bulk:more';

/// The console pane: its tabs by [ConsoleTab] name, its lines, its scroll
/// bar and the chip that returns to the newest line.
const String consoleTabHitPrefix = 'console:tab:';
const String consoleBodyHitId = 'console:body';
const String consoleBarHitId = 'console:bar';
const String consoleEndHitId = 'console:end';
const String consoleZoomHitId = 'console:zoom';
const String consoleWrapHitId = 'console:wrap';
const String consoleCopyHitId = 'console:copy';
const String consoleFindHitId = 'console:find';

/// Moves typing to the console of the focused server.
const String consoleSendHitId = 'console:send';

/// The prompt line, and the rows of the list above it by position.
const String promptHitId = 'app:prompt';
const String suggestionHitPrefix = 'suggestion:';

/// Table headings by [MonitorSort] name, and the active list filter.
const String sortHitPrefix = 'sort:';
const String sortReverseHitId = 'list:reverse';
const String filterHitId = 'list:filter';

/// Checks the server a menu was opened on, or copies names from it.
const String checkHitId = 'list:check';
const String copyNamesHitId = 'copy:names';

/// Ends the copy of a server to another machine.
const String stopCopyHitId = 'copy:stop';

/// The chart range over the selected server: a dropdown whose rows carry the
/// window in minutes behind [rangeHitPrefix].
const String rangeHitId = 'range';
const String rangeHitPrefix = 'range:';

/// A hint in the footer that stands for a key, by [TermEventKind] name.
const String keyHitPrefix = 'key:';

String keyHitId(TermEventKind kind) => '$keyHitPrefix${kind.name}';

const String quitHitId = 'app:quit';

/// The dropdowns.
const String consoleMenuHitId = 'menu:console';
const String viewMenuHitId = 'menu:view';
const String workspaceMenuHitId = 'menu:workspace';
const String serverMenuHitId = 'menu:server';

/// What the owner can do about an added machine, or to add one.
enum MachineAction { add, connect, check, update, rename, remove }

/// A machine's heading in the list, by machine ID. It opens the machine's menu.
const String machineHitPrefix = 'machine:';
const String _machineActionPrefix = 'machine-action:';

String machineActionHitId(MachineAction action, [String machine = '']) =>
    '$_machineActionPrefix${action.name}:$machine';

(MachineAction, String)? machineActionForId(String id) {
  if (!id.startsWith(_machineActionPrefix)) return null;
  final List<String> parts = id
      .substring(_machineActionPrefix.length)
      .split(':');
  return (MachineAction.values.byName(parts.first), parts.last);
}

/// Leaves the full-page view of one server.
const String detailBackHitId = 'view:back';
const String serverVersionsHitId = 'view:server-versions';
const String serverListHitId = 'view:server-list';
const commandsHitId = 'app:commands';
const shortcutsHitId = 'app:shortcuts';
const activityHitId = 'app:activity';

/// Build news that needs someone; opens the project it is about.
const String attentionHitId = 'app:attention';
const String updateHitId = 'app:update';

/// The selection action bar's button ids: what the chips over the selected
/// server do. `monitor_model.dart` builds the chips from these and
/// `monitor_screen.dart` dispatches on them, so — like [serverHitPrefix] —
/// emitter and dispatcher name every one of them from here and cannot drift
/// apart on a spelling.
const String actStartHitId = 'act:start';
const String actStopHitId = 'act:stop';
const String actRestartHitId = 'act:restart';
const String actConsoleHitId = 'act:console';
const String actDetailHitId = 'act:detail';
const String actMoreHitId = 'act:more';

/// The workspace action bar's button ids: what the chips act on the
/// workspace as a whole do. [wsNewHitId] is also the id of the `+ NEW` chip
/// the empty-workspace body draws, so both routes dispatch the same way.
const String wsNewHitId = 'ws:new';
const String wsBuildsHitId = 'ws:builds';
const String wsProjectsHitId = 'ws:projects';
const String wsTuningHitId = 'ws:tuning';
const String wsConsumerHitId = 'ws:consumer';
const String wsConsolesHitId = 'ws:consoles';
const String wsConnectHitId = 'ws:connect';
const String wsMoreHitId = 'ws:more';

/// Every dashboard button id, the header first and then both action bars.
/// Both halves of the contract are pinned to this list: the builders emit
/// exactly these ids (across the states that select between them) and the
/// screen dispatches on exactly these ids, so a control can never be drawn
/// with an id nothing acts on, nor acted on under an id nothing draws.
final List<String> monitorBarHitIds = <String>[
  AppTab.local.hitId,
  AppTab.remote.hitId,
  workspaceMenuHitId,
  updateHitId,
  actStartHitId,
  actStopHitId,
  actRestartHitId,
  actConsoleHitId,
  actDetailHitId,
  actMoreHitId,
  bulkStartHitId,
  bulkStopHitId,
  bulkRestartHitId,
  bulkDeleteHitId,
  bulkMoreHitId,
  clearSelectionHitId,
  wsNewHitId,
  wsBuildsHitId,
  wsProjectsHitId,
  wsTuningHitId,
  wsConsolesHitId,
  wsConnectHitId,
  wsMoreHitId,
];

/// A clickable region centered on its label [row] with [height] rows and
/// half-open column range `[colStart, colEnd)` (both 0-based), identified by
/// [id] and typed by [kind] so a caller can dispatch on what was clicked
/// without string-matching the id.
class MonitorHitbox {
  const MonitorHitbox({
    required this.id,
    required this.row,
    required this.colStart,
    required this.colEnd,
    required this.kind,
    this.height = 1,
  });

  final String id;
  final int row;
  final int height;
  int get top => row - height ~/ 2;
  final int colStart;
  final int colEnd;
  final MonitorHitKind kind;
}

/// A rendered frame: [rows] of visible terminal text plus every clickable
/// [hitboxes] region layered over it.
class MonitorFrame {
  const MonitorFrame({required this.rows, required this.hitboxes});

  final List<String> rows;
  final List<MonitorHitbox> hitboxes;
}

/// The id of the topmost hitbox containing the given cell.
///
/// [hitboxes] is searched last-to-first, so when two hitboxes overlap the
/// one added later — the one drawn on top — wins, mirroring how overlapping
/// UI is actually painted. Returns null when nothing matches.
String? hitTest(
  List<MonitorHitbox> hitboxes, {
  required int row,
  required int col,
}) {
  for (int index = hitboxes.length - 1; index >= 0; index--) {
    final MonitorHitbox box = hitboxes[index];
    if (row >= box.top &&
        row < box.top + box.height &&
        col >= box.colStart &&
        col < box.colEnd) {
      return box.id;
    }
  }
  return null;
}

/// Resolves a left-button release into an activation target.
///
/// A region activates only when the pointer was pressed and released over
/// the same hitbox. Keeping this rule pure makes the mouse contract explicit
/// for every target: dragging off cancels the click, and releasing over a
/// different control never activates either.
String? monitorReleaseTarget({
  required String? pressedId,
  required String? releasedId,
  required bool primaryButton,
}) => primaryButton && pressedId != null && releasedId == pressedId
    ? pressedId
    : null;
