import 'dart:async';

import '../instance_bulk.dart';
import 'monitor_frame_util.dart';
import 'monitor_modal.dart';

/// Dashboard actions which can finish without acquiring the terminal.
enum MonitorCommand {
  start('STARTING'),
  stop('STOPPING'),
  restart('RESTARTING'),
  kill('KILLING'),
  makeActive('SELECTING'),
  motd('UPDATING'),
  folder('OPENING');

  const MonitorCommand(this.label);
  final String label;

  static MonitorCommand? forButton(
    InstanceModalAction action, {
    required bool remote,
  }) => switch (action) {
    InstanceModalAction.start => start,
    InstanceModalAction.stop => stop,
    InstanceModalAction.restart => restart,
    InstanceModalAction.forceStop => kill,
    InstanceModalAction.makeActive when !remote => makeActive,
    InstanceModalAction.motd when !remote => motd,
    InstanceModalAction.folder when !remote => folder,
    _ => null,
  };

  static MonitorCommand? forBulk(InstanceBulkAction action) => switch (action) {
    InstanceBulkAction.start => start,
    InstanceBulkAction.stop => stop,
    InstanceBulkAction.restart => restart,
    InstanceBulkAction.forceStop => kill,
    _ => null,
  };
}

/// One per local workspace or remote panel. A running command survives tab
/// changes without retaining the old screen, its sampler or its terminal.
final class MonitorOperations {
  final _pending = <String, String>{};
  final _running = <Future<void>>{};
  final Map<String, void Function()> _stops = <String, void Function()>{};
  Map<String, String> get pending => Map.unmodifiable(_pending);
  bool contains(String id) => _pending.containsKey(id);
  bool get busy => _running.isNotEmpty;

  /// Whether the command running on [id] can end early.
  bool canStop(String id) => _stops.containsKey(id);
  void stop(String id) => _stops[id]?.call();
  Future<void> settle() => Future.wait(_running);

  void Function(Map<String, String> finished)? onComplete;
  void Function()? onChange;
  String? _notice;
  String? takeNotice() {
    final message = _notice;
    _notice = null;
    return message;
  }

  bool start(Map<String, String> labels, Future<String> Function() run) =>
      startBatch(labels, (_) => run());

  /// A live preflight may exclude a checked server. Release it immediately
  /// and never let completion of the batch clear a newer action on that row.
  bool startBatch(
    Map<String, String> labels,
    Future<String> Function(void Function(Map<String, String> eligible) narrow)
    run, {
    void Function()? stop,
  }) {
    if (labels.isEmpty || labels.keys.any(contains)) return false;
    _pending.addAll(labels);
    if (stop != null) {
      for (final String id in labels.keys) {
        _stops[id] = stop;
      }
    }
    final targets = Map<String, String>.of(labels);
    void narrow(Map<String, String> eligible) {
      _pending.removeWhere(
        (id, _) => targets.containsKey(id) && !eligible.containsKey(id),
      );
      targets.removeWhere((id, _) => !eligible.containsKey(id));
      targets.updateAll((id, _) => eligible[id]!);
      _pending.addAll(targets);
      onChange?.call();
    }

    // Yield to the input handler first, including for synchronous failures.
    final task = Future(() => run(narrow)).then<void>(
      (message) {
        _notice = monitorPlainText(message);
      },
      onError: (Object error) {
        final reason = error is StateError ? error.message : error.toString();
        _notice = 'Failed · ${monitorPlainText(reason).trim()}';
      },
    );
    _running.add(task);
    unawaited(
      task.whenComplete(() {
        _running.remove(task);
        for (final id in targets.keys) {
          _pending.remove(id);
          _stops.remove(id);
        }
        onComplete?.call(targets);
      }),
    );
    return true;
  }
}
