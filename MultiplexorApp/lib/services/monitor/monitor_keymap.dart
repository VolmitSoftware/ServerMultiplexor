/// The monitor dashboard's key bindings and range cycle, kept pure and
/// separate from the event loop so both can be reasoned about (and the
/// bindings tested) without a terminal.
library;

import '../../utils/terminal/term_events.dart';

/// Everything one key can ask of the dashboard while the prompt has no focus.
/// [MonitorAction.up] and [MonitorAction.down] also stand for the wheel; the
/// screen decides from the pointer what that scrolls.
enum MonitorAction {
  up,
  down,
  extendUp,
  extendDown,
  first,
  last,
  pageUp,
  pageDown,
  open,
  detail,
  start,
  restart,
  stop,
  kill,
  delete,
  attach,
  focusConsole,
  consolesGrid,
  slash,
  find,
  zoom,
  filter,
  sort,
  newInstance,
  projects,
  attention,
  resumeBuilds,
  bulkMenu,
  workspaceCard,
  versions,
  update,
  toggleSelection,
  checkNext,
  setPrimary,
  selectAll,
  invertSelection,
  clearSelection,
  toggleList,
  commands,
  shortcuts,
  activity,
  menu,
  localTab,
  remoteTab,
  nextTab,
  previousTab,
  switchConsumer,
  cycleRange,
  repaint,
  quit,
  back,
  none,
}

/// The chart/history windows `r` cycles through, shortest first.
const List<Duration> monitorRanges = <Duration>[
  Duration(minutes: 15),
  Duration(hours: 1),
  Duration(hours: 6),
  Duration(hours: 24),
  Duration(days: 7),
];

/// The window after [current] in [monitorRanges], wrapping at the end. A
/// duration that is not one of the cycled windows restarts the cycle at the
/// shortest one rather than being silently kept.
Duration nextRange(Duration current) {
  final int index = monitorRanges.indexOf(current);
  if (index < 0) {
    return monitorRanges.first;
  }
  return monitorRanges[(index + 1) % monitorRanges.length];
}

/// The action [event] is bound to, or [MonitorAction.none].
///
/// Letters are case-sensitive. Uppercase ones interrupt a server (`S`, `R`,
/// `X`), so a missed shift key never does.
MonitorAction monitorActionForEvent(
  TermEvent event, {
  bool groupedLocal = false,
}) => switch (event.kind) {
  TermEventKind.arrowUp when event.shift => MonitorAction.extendUp,
  TermEventKind.arrowDown when event.shift => MonitorAction.extendDown,
  TermEventKind.arrowUp || TermEventKind.wheelUp => MonitorAction.up,
  TermEventKind.arrowDown || TermEventKind.wheelDown => MonitorAction.down,
  TermEventKind.arrowRight => MonitorAction.focusConsole,
  TermEventKind.home => MonitorAction.first,
  TermEventKind.end => MonitorAction.last,
  TermEventKind.pageUp => MonitorAction.pageUp,
  TermEventKind.pageDown => MonitorAction.pageDown,
  TermEventKind.enter => MonitorAction.open,
  TermEventKind.escape => MonitorAction.back,
  TermEventKind.ctrlC => MonitorAction.quit,
  TermEventKind.ctrlK => MonitorAction.commands,
  TermEventKind.tab when event.shift => MonitorAction.previousTab,
  TermEventKind.tab => MonitorAction.nextTab,
  TermEventKind.backspace || TermEventKind.delete => MonitorAction.delete,
  TermEventKind.control => switch (event.char) {
    'f' => MonitorAction.find,
    'l' => MonitorAction.repaint,
    'o' => MonitorAction.zoom,
    _ => MonitorAction.none,
  },
  TermEventKind.char when groupedLocal && event.char == ' ' =>
    MonitorAction.setPrimary,
  TermEventKind.char => _charAction(event.char),
  _ => MonitorAction.none,
};

MonitorAction _charAction(String char) => switch (char) {
  '1' => MonitorAction.localTab,
  '2' => MonitorAction.remoteTab,
  '3' || 'p' => MonitorAction.projects,
  'k' => MonitorAction.up,
  'j' => MonitorAction.down,
  'l' => MonitorAction.focusConsole,
  '/' => MonitorAction.slash,
  ' ' => MonitorAction.toggleSelection,
  'v' => MonitorAction.checkNext,
  'a' => MonitorAction.selectAll,
  'i' => MonitorAction.invertSelection,
  'x' => MonitorAction.clearSelection,
  'd' || 'D' => MonitorAction.detail,
  's' => MonitorAction.start,
  'S' => MonitorAction.stop,
  'R' => MonitorAction.restart,
  'X' => MonitorAction.kill,
  'O' => MonitorAction.attach,
  'g' || 'G' => MonitorAction.consolesGrid,
  'f' => MonitorAction.filter,
  'o' => MonitorAction.sort,
  'h' => MonitorAction.toggleList,
  'n' || '+' => MonitorAction.newInstance,
  '!' => MonitorAction.attention,
  'z' => MonitorAction.resumeBuilds,
  'b' => MonitorAction.bulkMenu,
  'm' => MonitorAction.menu,
  'w' => MonitorAction.workspaceCard,
  'V' => MonitorAction.versions,
  'u' => MonitorAction.update,
  '?' => MonitorAction.shortcuts,
  'e' => MonitorAction.activity,
  'c' => MonitorAction.switchConsumer,
  'r' => MonitorAction.cycleRange,
  'q' => MonitorAction.quit,
  _ => MonitorAction.none,
};
