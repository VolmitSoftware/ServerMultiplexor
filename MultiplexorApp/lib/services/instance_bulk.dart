import 'runtime_state.dart';

enum InstanceBulkAction {
  start('Start', 'Started', 'STARTING'),
  stop('Stop', 'Stopped', 'STOPPING'),
  restart('Restart', 'Restarted', 'RESTARTING'),
  forceStop('Force stop', 'Force-stopped', 'KILLING'),
  backup('Back up', 'Backed up', 'BACKING UP'),
  delete('Delete', 'Deleted', 'DELETING'),

  /// Remote panels only.
  reinstall('Reinstall', 'Reinstalled', 'INSTALLING');

  const InstanceBulkAction(this.label, this.done, this.progress);

  final String label;
  final String done;

  /// The state shown on a server while the action runs on it.
  final String progress;

  /// The word `instance bulk` takes, empty for an action it does not have.
  String get command => switch (this) {
    forceStop => 'force-stop',
    reinstall => '',
    _ => name,
  };

  static InstanceBulkAction? forCommand(String command) => values
      .where(
        (InstanceBulkAction action) =>
            action.command.isNotEmpty && action.command == command,
      )
      .firstOrNull;
}

/// Binds destructive confirmation to the exact selected set, in stable order.
String instanceBulkDeleteToken(List<String> names) {
  if (names.isEmpty || names.any((String name) => name.isEmpty)) {
    throw ArgumentError('Bulk deletion requires explicit instance names.');
  }
  final List<String> selected = names.toSet().toList()..sort();
  return 'DELETE ${selected.join(',')}';
}

/// The one-line result of a bulk [action] that reached [count] servers and
/// passed over [skipped] that could not take it.
String instanceBulkOutcome(
  InstanceBulkAction action,
  int count, {
  required int skipped,
}) {
  if (count == 0) {
    return 'Nothing to ${action.label.toLowerCase()}: $skipped selected '
        '${skipped == 1 ? 'server' : 'servers'} skipped';
  }
  final String servers = count == 1 ? 'server' : 'servers';
  return skipped == 0
      ? '${action.done} $count $servers'
      : '${action.done} $count $servers · $skipped skipped';
}

/// A null reason means this action can apply to the current instance state.
String? instanceBulkSkipReason(
  InstanceBulkAction action,
  RuntimeState state, {
  required bool locked,
}) => switch (action) {
  InstanceBulkAction.start =>
    state == RuntimeState.stopped ? null : 'already ${state.name}',
  InstanceBulkAction.stop || InstanceBulkAction.forceStop =>
    state == RuntimeState.stopped ? 'already stopped' : null,
  InstanceBulkAction.restart =>
    state == RuntimeState.running ? null : 'not running',
  InstanceBulkAction.backup =>
    state == RuntimeState.stopped ? null : 'running, stop it first',
  InstanceBulkAction.delete => locked ? 'instance is locked' : null,
  InstanceBulkAction.reinstall => null,
};
