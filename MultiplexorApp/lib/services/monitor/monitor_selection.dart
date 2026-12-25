import '../instance_bulk.dart';
import '../runtime_state.dart';
import 'monitor_frame_util.dart';
import 'monitor_network_tree.dart';

/// Checked identities are independent of the keyboard's focused row.
/// Refreshes prune disappeared identities without selecting new servers.
/// A provider that could not be reached says nothing about which servers
/// exist, so an [MonitorSnapshot.unavailable] snapshot prunes nothing.
final class MonitorSelection {
  final Set<String> _checked = <String>{};
  String? _scope;

  Set<String> get checked => Set<String>.unmodifiable(_checked);
  bool get isEmpty => _checked.isEmpty;

  void reconcile(MonitorSnapshot snapshot) {
    if (snapshot.unavailable) return;
    final String scope = '${snapshot.view.name}:${snapshot.consumerName}';
    if (_scope != scope) {
      _checked.clear();
      _scope = scope;
    }
    _checked.retainAll(snapshot.instances);
  }

  void toggle(String instance, MonitorSnapshot snapshot) {
    reconcile(snapshot);
    if (!snapshot.instances.contains(instance)) return;
    if (!_checked.remove(instance)) _checked.add(instance);
  }

  void toggleAll(MonitorSnapshot snapshot) {
    reconcile(snapshot);
    if (_checked.length == snapshot.instances.length) {
      _checked.clear();
    } else {
      _checked.addAll(snapshot.instances);
    }
  }

  /// Checks or unchecks [instances] together.
  void set(Iterable<String> instances, {required bool checked}) =>
      checked ? _checked.addAll(instances) : _checked.removeAll(instances);

  void invert(MonitorSnapshot snapshot) {
    reconcile(snapshot);
    final Set<String> next = snapshot.instances.toSet().difference(_checked);
    _checked
      ..clear()
      ..addAll(next);
  }

  void clear() => _checked.clear();

  List<String> targets(MonitorSnapshot snapshot) {
    reconcile(snapshot);
    return List<String>.unmodifiable(
      snapshot.instances.where(_checked.contains),
    );
  }
}

/// Presentation eligibility. Commands recheck current state and permissions.
bool monitorBulkEligible(
  MonitorSnapshot snapshot,
  String instance,
  InstanceBulkAction action,
) {
  if (!snapshot.instances.contains(instance)) return false;
  final bool remote = snapshot.view == MonitorView.remote;
  final bool blocked = snapshot.operationBlockReasonFor(instance) != null;
  if (blocked && !remote) return false;
  if (action == InstanceBulkAction.delete) {
    return remote || !snapshot.flagsFor(instance).locked;
  }
  if (action == InstanceBulkAction.reinstall) return remote;
  if (blocked) return false;
  final RuntimeState? state = snapshot.latestFor(instance)?.state;
  return switch (action) {
    InstanceBulkAction.start => state == RuntimeState.stopped,
    InstanceBulkAction.stop || InstanceBulkAction.forceStop =>
      state != null && state != RuntimeState.stopped,
    InstanceBulkAction.restart => state == RuntimeState.running,
    InstanceBulkAction.backup => !remote && state == RuntimeState.stopped,
    InstanceBulkAction.delete || InstanceBulkAction.reinstall => false,
  };
}

/// Remote deletes and reinstalls ask on a cleared terminal, for a phrase to be
/// typed. Everything else runs behind the dashboard.
bool monitorBulkPrompts(MonitorView view, InstanceBulkAction action) =>
    view == MonitorView.remote &&
    (action == InstanceBulkAction.delete ||
        action == InstanceBulkAction.reinstall);

/// How the screen's view state follows a reloaded snapshot.
typedef MonitorReload = ({
  /// The focused row, indexing [focusBasis].
  int selectedIndex,

  /// The instance list the focus was last placed against.
  List<String> focusBasis,

  /// The detail view or the instance card names a server that is gone.
  bool closeDetail,
  bool closeModal,
});

/// Applies [next] to the focus and the open views. Focus follows its
/// server by identity against [focusBasis], the last listing it was placed
/// in. An [MonitorSnapshot.unavailable] snapshot lists nothing, so it moves
/// nothing and closes nothing: focus returns to its server when the
/// provider answers again. A [fleet] without [detailInstance] or
/// [modalInstance] closes that view, so no action can reach a deleted server
/// through it; one the list filter hides stays open.
MonitorReload applyMonitorReload({
  required MonitorSnapshot next,
  required List<String> fleet,
  required List<String> focusBasis,
  required int selectedIndex,
  String? detailInstance,
  String? modalInstance,
}) {
  final bool closeDetail =
      !next.unavailable &&
      detailInstance != null &&
      !fleet.contains(detailInstance);
  final bool closeModal =
      !next.unavailable &&
      modalInstance != null &&
      !fleet.contains(modalInstance);
  // A filter that matches nothing leaves the focus where it was, too.
  if (next.unavailable || next.instances.isEmpty && fleet.isNotEmpty) {
    return (
      selectedIndex: selectedIndex,
      focusBasis: focusBasis,
      closeDetail: closeDetail,
      closeModal: closeModal,
    );
  }
  return (
    selectedIndex: reconcileMonitorFocus(
      previous: focusBasis,
      next: next.instances,
      selectedIndex: selectedIndex,
    ),
    focusBasis: next.instances,
    closeDetail: closeDetail,
    closeModal: closeModal,
  );
}
