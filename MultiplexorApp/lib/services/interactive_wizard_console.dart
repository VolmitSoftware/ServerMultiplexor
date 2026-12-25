part of 'interactive_wizard.dart';

/// The power signal that carries out [command] on a remote server in
/// [currentState], null when there is nothing left to do.
///
/// Restarting an offline server starts it, as on the Local dashboard.
PterodactylPowerSignal? remotePowerSignal(
  MonitorCommand command, {
  required String currentState,
}) {
  final bool offline = currentState.trim().toLowerCase() == 'offline';
  return switch (command) {
    MonitorCommand.start => offline ? PterodactylPowerSignal.start : null,
    MonitorCommand.restart =>
      offline ? PterodactylPowerSignal.start : PterodactylPowerSignal.restart,
    MonitorCommand.stop => offline ? null : PterodactylPowerSignal.stop,
    MonitorCommand.kill => offline ? null : PterodactylPowerSignal.kill,
    _ => throw StateError('Local command on remote server'),
  };
}

/// What the dashboard shows of a server's console and what it types into it.
extension _ConsoleWizard on InteractiveWizard {
  /// The console capture and log file of a local server, by consumer root.
  LogConsole? _localConsole(Map<ConsumerProfile, String> roots, String id) {
    final ServerId? server = ServerId.tryParse(id);
    if (server == null) return null;
    if (server.machine case final String id) {
      final Machine? machine;
      try {
        machine = links.store.find(id);
      } on Exception {
        // The heading already says that the list of machines is unreadable.
        return null;
      }
      if (machine == null) return null;
      final MachineConnection connection = links.connection(machine);
      return LogConsole(
        console: MachineLog(connection, server, console: true),
        log: MachineLog(connection, server, console: false),
        depth: Ui.theme.depth,
      );
    }
    final String? root = roots[server.profile];
    if (root == null) return null;
    return LogConsole(
      console: FileLog(p.join(root, 'state', 'runtime', '${server.name}.log')),
      log: FileLog(
        p.join(root, 'instances', server.name, 'logs', 'latest.log'),
      ),
      depth: Ui.theme.depth,
    );
  }

  Future<void> _sendLocalCommand(String id, String command) async {
    final ServerId server =
        ServerId.tryParse(id) ?? ServerId(_activeConsumer(), id);
    final ServerCommands source = _commandsFor(
      server.profile,
      machine: server.machine,
    );
    try {
      final CapturedResult result = await source.capture(<String>[
        'runtime',
        'command',
        server.name,
        command,
      ]);
      if (!result.success) throw StateError(_commandError(result));
    } finally {
      source.disposeRcon();
    }
  }

  /// Opens the terminals of every running server on the platform of [id].
  Future<void> _attachLocalConsoles(String? id) async {
    final ServerId? server = ServerId.tryParse(id ?? '');
    if (server == null) return _quickConsoles();
    await _targeting(server.profile, server.machine, _quickConsoles);
  }

  Future<String> _remoteCommand(
    PterodactylProfile? profile,
    String identifier,
    MonitorCommand command,
  ) async {
    if (profile == null) throw StateError('Remote panel unavailable');
    final PterodactylResourceUsage resources = await pterodactyl.resources(
      profile.id,
      identifier,
    );
    final PterodactylPowerSignal? signal = remotePowerSignal(
      command,
      currentState: resources.currentState,
    );
    if (signal == null) {
      return '$identifier already '
          '${command == MonitorCommand.start ? 'running' : 'stopped'}';
    }
    await pterodactyl.power(profile.id, identifier, signal);
    return signal == PterodactylPowerSignal.stop
        ? 'Stopped $identifier'
        : 'Sent ${signal.name} to $identifier';
  }
}
