import '../../models/consumer_profile.dart';
import '../../cli/command_help.dart';
import 'machine.dart';
import 'machine_commands.dart';
import 'machine_connection.dart';
import 'machine_ssh.dart';
import 'machine_store.dart';

/// The saved machines and their open connections.
final class MachineLinks {
  MachineLinks(this.store, {MachineSsh? ssh, MachineChannelOpener? open})
    : ssh = ssh ?? MachineSsh(store.knownHosts),
      _open = open;

  final MachineStore store;
  final MachineSsh ssh;
  final MachineChannelOpener? _open;
  final Map<String, MachineConnection> _connections =
      <String, MachineConnection>{};

  /// What this computer runs.
  String get version => multiplexorVersion;

  List<Machine> get machines => store.list();

  /// The shared connection to [machine]. Changed SSH settings replace it.
  MachineConnection connection(Machine machine) {
    final MachineConnection? existing = _connections[machine.id];
    if (existing != null && existing.reaches(machine)) {
      existing.machine = machine;
      return existing;
    }
    existing?.close();
    return _connections[machine.id] = separate(machine);
  }

  /// A connection of its own, for transfers that would hold back the shared
  /// one. The caller closes it.
  MachineConnection separate(Machine machine) =>
      MachineConnection(machine, open: _open ?? ssh.open);

  MachineCommands commands(Machine machine, ConsumerProfile profile) =>
      MachineCommands(connection(machine), ssh, profile);

  Future<void> forget(String id) async => _connections.remove(id)?.close();

  Future<void> close() async {
    final List<MachineConnection> open = _connections.values.toList();
    _connections.clear();
    await Future.wait(<Future<void>>[
      for (final MachineConnection connection in open) connection.close(),
    ]);
  }
}
