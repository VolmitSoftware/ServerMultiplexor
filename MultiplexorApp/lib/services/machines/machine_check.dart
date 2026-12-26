import 'dart:async';
import 'dart:io';

import '../../models/consumer_profile.dart';
import 'machine.dart';
import 'machine_connection.dart';
import 'machine_links.dart';
import 'machine_protocol.dart';
import 'machine_server.dart';
import 'machine_tools.dart';

enum MachineCheckLevel { pass, warn, fail }

typedef MachineCheck = ({MachineCheckLevel level, String text});

/// Whether this computer can work with [machine], and what is missing there.
Future<List<MachineCheck>> checkMachine(
  MachineLinks links,
  Machine machine,
) async {
  final List<MachineCheck> checks = <MachineCheck>[];
  void add(MachineCheckLevel level, String text) =>
      checks.add((level: level, text: text));
  void expect(bool good, String text, {bool needed = true}) => add(
    good
        ? MachineCheckLevel.pass
        : needed
        ? MachineCheckLevel.fail
        : MachineCheckLevel.warn,
    text,
  );

  final MachineConnection connection = links.connection(machine);
  final MachineFrame status;
  try {
    status = await connection.request('tools');
  } on MachineOffline catch (error) {
    add(MachineCheckLevel.fail, error.message);
    return checks;
  }
  add(
    MachineCheckLevel.pass,
    'Connected to ${machine.target} '
    '(${machine.system.label} ${machine.architecture}, ${machine.root})',
  );
  final bool current =
      connection.greeting['version'] == links.version &&
      connection.greeting['build'] == multiplexorBuildId;
  expect(
    current,
    current
        ? 'Multiplexor ${links.version}'
        : 'Another build of Multiplexor. Run machine update ${machine.id}',
    needed: false,
  );
  final int? java = status.value<int?>('java');
  expect(
    java != null && java >= machineJava,
    java == null ? 'Java is missing' : 'Java $java',
    needed: java == null,
  );
  final bool tmux = status.value<bool>('tmux');
  if (machine.system != MachineSystem.windows) {
    expect(tmux, tmux ? 'tmux' : 'tmux is missing');
  }
  if (status.value<int?>('free') case final int free) {
    final double gibibytes = free / (1024 * 1024 * 1024);
    expect(
      gibibytes >= 5,
      '${gibibytes.toStringAsFixed(1)} GiB of disk free',
      needed: false,
    );
  }
  final Map<int, List<String>> ports = await links
      .commands(machine, ConsumerProfile.plugin)
      .configuredInstancePorts();
  final String host = await links.ssh.hostName(machine.address) ?? machine.host;
  final List<String> open = <String>[];
  bool reachable = true;
  await Future.wait(<Future<void>>[
    for (final MapEntry<int, List<String>> entry in ports.entries)
      _answers(host, _rconPort(entry.key)).then((bool? answers) {
        if (answers == null) reachable = false;
        if (answers ?? false) {
          open.add('${entry.value.join(', ')} (${_rconPort(entry.key)})');
        }
      }),
  ]);
  if (open.isNotEmpty) {
    add(
      MachineCheckLevel.warn,
      'RCON can be reached from this computer: ${open.join(', ')}',
    );
  } else if (ports.isNotEmpty && reachable) {
    add(MachineCheckLevel.pass, 'RCON cannot be reached from this computer');
  }
  return checks;
}

int _rconPort(int port) => port + 10000 <= 65535 ? port + 10000 : port - 10000;

/// Null when [host] has no address here, such as behind a jump host.
Future<bool?> _answers(String host, int port) async {
  try {
    final Socket socket = await Socket.connect(
      host.replaceAll(RegExp(r'[\[\]]'), ''),
      port,
      timeout: const Duration(seconds: 3),
    );
    socket.destroy();
    return true;
  } on SocketException catch (error) {
    return error.message.contains('lookup') ? null : false;
  } on OSError {
    // Dart throws this bare when the connection is reset right away.
    return false;
  }
}
