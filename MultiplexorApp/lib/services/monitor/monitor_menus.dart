/// The rows of the dashboard's dropdowns and context menus. Every row carries
/// the id of the control or action it stands for, so the screen dispatches a
/// menu the way it dispatches a click.
library;

import '../../utils/terminal/button.dart';
import '../../utils/terminal/popup_menu.dart';
import '../instance_bulk.dart';
import '../runtime_state.dart';
import '../space_menu.dart';
import 'console_view.dart';
import 'metric_sample.dart';
import 'monitor_frame_util.dart';
import 'monitor_hitbox.dart';
import 'monitor_keymap.dart';
import 'monitor_layout.dart';
import 'monitor_list_view.dart';
import 'monitor_modal.dart';

const String _bulkPrefix = 'bulk:';

/// The row or chip that runs [action] on the checked servers.
String bulkHitId(InstanceBulkAction action) => '$_bulkPrefix${action.name}';

InstanceBulkAction? bulkActionForId(String id) => id.startsWith(_bulkPrefix)
    ? InstanceBulkAction.values.asNameMap()[id.substring(_bulkPrefix.length)]
    : null;

/// The menu of one server: what runs it, then the rest by group, danger last.
/// [checked] is null on the server's own view, which has no list to check it
/// in and nowhere further to go.
List<PopupItem> serverMenuItems({
  required MetricSample? latest,
  required bool remote,
  required bool locked,
  required bool isolated,
  required bool blocked,
  required bool busy,
  required bool? checked,
  bool elsewhere = false,
  bool machines = false,
  bool stoppable = false,
}) {
  final RuntimeState? state = latest?.state;
  PopupItem row(ButtonSpec button) => PopupItem(
    id: button.id,
    label: button.label,
    key: _serverKey(button),
    value: busy
        ? 'busy'
        : button.enabled
        ? ''
        : blocked
        ? 'blocked'
        : button.danger && locked
        ? 'locked'
        : state == null || state == RuntimeState.stopped
        ? 'stopped'
        : 'running',
    danger: button.danger,
    enabled: button.enabled && !busy,
  );
  final List<MenuSection> sections = instanceMenuSections(
    remote: remote,
    latest: latest,
    locked: locked,
    isolated: isolated,
    blocked: blocked,
    elsewhere: elsewhere,
    machines: machines,
  );
  return <PopupItem>[
    if (stoppable) ...<PopupItem>[
      const PopupItem(id: stopCopyHitId, label: 'Stop copying'),
      const PopupItem.separator(),
    ],
    for (final ButtonSpec button in sections.first.buttons)
      if (checked != null || button.id != actDetailHitId) row(button),
    const PopupItem.separator(),
    for (final MenuSection section in sections.sublist(1, sections.length - 1))
      PopupItem(
        id: section.title,
        label: section.title,
        children: section.buttons.map(row).toList(),
      ),
    if (checked != null)
      PopupItem(id: checkHitId, label: checked ? 'Uncheck' : 'Check', key: 'v'),
    const PopupItem(id: copyNamesHitId, label: 'Copy name'),
    const PopupItem.separator(),
    ...sections.last.buttons.map(row),
  ];
}

/// The key a server action has on the dashboard, else the one on its card.
/// Factory reset has none: its card key is a shift away from force stop.
String _serverKey(ButtonSpec button) =>
    switch (instanceModalActionForId(button.id)) {
      InstanceModalAction.stop => 'S',
      InstanceModalAction.restart => 'R',
      InstanceModalAction.console => 'O',
      InstanceModalAction.forceStop => 'X',
      InstanceModalAction.factoryReset => '',
      _ => button.shortcut ?? '',
    };

/// The menu of the checked servers. [count] says how many of them can take
/// an action.
List<PopupItem> bulkMenuItems({
  required bool remote,
  required int Function(InstanceBulkAction action) count,
  required bool running,
}) {
  PopupItem row(InstanceBulkAction action, String key, {bool danger = false}) {
    final int ready = count(action);
    return PopupItem(
      id: bulkHitId(action),
      label: action.label,
      key: key,
      value: ready == 0 ? '' : '$ready',
      danger: danger,
      enabled: ready > 0,
    );
  }

  return <PopupItem>[
    row(InstanceBulkAction.start, 's'),
    row(InstanceBulkAction.stop, 'S'),
    row(InstanceBulkAction.restart, 'R'),
    if (!remote) row(InstanceBulkAction.backup, 'b'),
    const PopupItem.separator(),
    PopupItem(id: consoleSendHitId, label: 'Send a command', enabled: running),
    const PopupItem(id: copyNamesHitId, label: 'Copy names'),
    const PopupItem(id: clearSelectionHitId, label: 'Clear checks', key: 'x'),
    const PopupItem.separator(),
    row(InstanceBulkAction.forceStop, 'X', danger: true),
    if (remote) row(InstanceBulkAction.reinstall, '', danger: true),
    row(InstanceBulkAction.delete, 'Del', danger: true),
  ];
}

/// The menu of the console pane. [attach] offers the server's own terminal.
List<PopupItem> consoleMenuItems({
  required ConsoleView view,
  required bool wrap,
  required bool zoomed,
  required bool attach,
}) => <PopupItem>[
  PopupItem(
    id: consoleCopyHitId,
    label: view.hasSelection ? 'Copy selection' : 'Copy what is shown',
    key: 'c',
  ),
  const PopupItem(id: consoleFindHitId, label: 'Find', key: 'Ctrl+F'),
  PopupItem(
    id: consoleEndHitId,
    label: 'Newest line',
    key: 'End',
    enabled: !view.following,
  ),
  const PopupItem.separator(),
  for (final ConsoleTab tab in view.tabs)
    PopupItem(
      id: '$consoleTabHitPrefix${tab.name}',
      label: tab.label,
      checked: tab == view.tab,
    ),
  const PopupItem.separator(),
  PopupItem(id: consoleWrapHitId, label: 'Wrap lines', checked: wrap),
  PopupItem(
    id: consoleZoomHitId,
    label: 'Full size',
    key: 'Ctrl+O',
    checked: zoomed,
  ),
  if (attach) ...<PopupItem>[
    const PopupItem.separator(),
    const PopupItem(id: actConsoleHitId, label: 'Open terminal', key: 'O'),
  ],
];

/// The orders the list can be in. Picking the current one turns it around.
List<PopupItem> sortMenuItems(MonitorListView list) => <PopupItem>[
  for (final MonitorSort sort in MonitorSort.values)
    PopupItem(
      id: '$sortHitPrefix${sort.name}',
      label: _sortLabel(sort),
      checked: sort == list.sort,
    ),
  const PopupItem.separator(),
  PopupItem(id: sortReverseHitId, label: 'Reverse', checked: list.reversed),
];

String _sortLabel(MonitorSort sort) =>
    sort.column.isEmpty ? 'Name' : sort.column;

List<PopupItem> rangeMenuItems(Duration current) => <PopupItem>[
  for (final Duration range in monitorRanges)
    PopupItem(
      id: '$rangeHitPrefix${range.inMinutes}',
      label: rangeLabel(range),
      checked: range == current,
    ),
];

/// Everything that changes how the dashboard looks. [servers] is false for an
/// empty fleet and [scenes] where the terminal cannot draw them.
List<PopupItem> viewMenuItems({
  required MonitorLayout layout,
  required MonitorListView list,
  required bool servers,
  required bool zoomed,
  required bool scenes,
}) => <PopupItem>[
  if (servers) ...<PopupItem>[
    PopupItem(
      id: serverListHitId,
      label: 'Server list',
      key: 'h',
      checked: !layout.listHidden,
    ),
    PopupItem(
      id: consoleZoomHitId,
      label: 'Full-size console',
      key: 'Ctrl+O',
      checked: zoomed,
    ),
    PopupItem(
      id: consoleWrapHitId,
      label: 'Wrap console lines',
      checked: layout.wrap,
    ),
    const PopupItem.separator(),
    PopupItem(
      id: 'sort',
      label: 'Sort',
      value: _sortLabel(list.sort),
      children: sortMenuItems(list),
    ),
    const PopupItem(id: filterHitId, label: 'Filter', key: 'f'),
    PopupItem(
      id: 'range',
      label: 'Chart range',
      value: rangeLabel(layout.range),
      children: rangeMenuItems(layout.range),
    ),
  ],
  if (scenes)
    PopupItem(
      id: 'scene',
      label: 'Space',
      value: layout.space.scene.label,
      children: spaceMenuItems(layout.space),
    ),
  const PopupItem.separator(),
  const PopupItem(id: activityHitId, label: 'Activity', key: 'e'),
  const PopupItem(id: shortcutsHitId, label: 'Shortcuts', key: '?'),
];

/// What can be done about an added machine.
List<PopupItem> machineMenuItems(MonitorMachine machine) => <PopupItem>[
  if (!machine.online)
    PopupItem(
      id: machineActionHitId(MachineAction.connect, machine.id),
      label: 'Connect now',
    ),
  PopupItem(
    id: machineActionHitId(MachineAction.check, machine.id),
    label: 'Check',
  ),
  PopupItem(
    id: machineActionHitId(MachineAction.update, machine.id),
    label: 'Update Multiplexor',
  ),
  PopupItem(
    id: machineActionHitId(MachineAction.rename, machine.id),
    label: 'Rename',
  ),
  const PopupItem.separator(),
  PopupItem(
    id: machineActionHitId(MachineAction.remove, machine.id),
    label: 'Remove',
    danger: true,
  ),
];

/// Everything that acts on the workspace rather than on one server.
/// [machines] are the added ones, null where none can be added.
List<PopupItem> workspaceMenuItems({
  required bool remote,
  required bool networks,
  required bool software,
  required bool consoles,
  required bool update,
  List<MonitorMachine>? machines,
}) {
  PopupItem row(ButtonSpec button) => PopupItem(
    id: button.id,
    label: button.label,
    key: button.shortcut ?? '',
    danger: button.danger,
  );
  final List<MenuSection> sections = workspaceMenuSections(
    remote: remote,
    networks: networks,
  );
  return <PopupItem>[
    for (final MenuSection section in sections) ...<PopupItem>[
      PopupItem.separator(section.title),
      ...section.buttons.map(row),
      if (section.title == 'Servers' && consoles)
        const PopupItem(id: wsConsolesHitId, label: 'All consoles', key: 'g'),
      if (section.title == 'Build') ...<PopupItem>[
        if (software)
          const PopupItem(
            id: serverVersionsHitId,
            label: 'Server software',
            key: 'V',
          ),
        const PopupItem(id: attentionHitId, label: 'Build issues', key: '!'),
      ],
      if (update && section == sections[remote ? 0 : sections.length - 2])
        const PopupItem(id: updateHitId, label: 'Check for updates'),
      if (section.title == 'Servers' && machines != null) ...<PopupItem>[
        const PopupItem.separator('Machines'),
        for (final MonitorMachine machine in machines)
          PopupItem(
            id: '$machineHitPrefix${machine.id}',
            label: machine.name,
            value: machine.status,
            children: machineMenuItems(machine),
          ),
        PopupItem(
          id: machineActionHitId(MachineAction.add),
          label: 'Add machine',
        ),
      ],
    ],
  ];
}
