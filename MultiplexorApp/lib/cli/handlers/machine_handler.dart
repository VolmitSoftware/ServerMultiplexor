import 'dart:convert';
import 'dart:io';

import '../../models/consumer_profile.dart';
import '../../services/app_context.dart';
import '../../services/machines/copy_manifest.dart';
import '../../services/machines/machine.dart';
import '../../services/machines/machine_check.dart';
import '../../services/machines/machine_prompts.dart';
import '../../services/machines/machine_setup.dart';
import '../../services/machines/machine_store.dart';
import '../../services/machines/machine_transfer.dart';
import '../../services/machines/server_id.dart';
import '../../services/native_command_service.dart';
import '../../services/projects/project_process.dart';

Future<int> handleMachine(List<String> args) async {
  final MachineStore store = machineLinks.store;
  final List<String> names = <String>[];
  final Map<String, String> options = <String, String>{};
  for (int index = 1; index < args.length; index++) {
    final String word = args[index];
    if (!word.startsWith('--')) {
      names.add(word);
    } else if (word == '--json' || word == '--all') {
      options[word] = '';
    } else {
      options[word] = args[++index];
    }
  }
  final MachineSetup setup = MachineSetup(machineLinks, PromptSetupView());
  switch (args.first) {
    case 'list':
      final List<Machine> machines = store.list();
      if (options.containsKey('--json')) {
        stdout.writeln(
          jsonEncode(<Object?>[
            for (final Machine machine in machines) machine.toJson(),
          ]),
        );
        return 0;
      }
      for (final Machine machine in machines) {
        stdout.writeln(
          <String>[
            machine.name,
            machine.target,
            '${machine.system.label} ${machine.architecture}',
            machine.root,
          ].join('\t'),
        );
      }
      return 0;
    case 'add':
      final MachineAddress? login = Machine.parseLogin(names[1]);
      if (login == null) {
        throw FormatException('Not an SSH login: ${names[1]}');
      }
      try {
        final Machine machine = await setup.add(
          names.first,
          (
            target: login.target,
            port: login.port,
            identityFile: switch (options['--identity']) {
              final String path => File(path).absolute.path,
              null => null,
            },
          ),
          workspace: options['--workspace'],
          hostKey: options['--host-key'],
        );
        stdout.writeln('[OK] Added ${machine.name}: ${machine.root}');
        return 0;
      } on MachineSetupCancelled {
        stderr.writeln('[ERROR] Nothing was added');
        return 1;
      }
    case 'update':
      if (names.isEmpty != options.containsKey('--all')) {
        throw const FormatException('Name one machine or use --all.');
      }
      return updateMachines(
        options.containsKey('--all')
            ? store.list()
            : <Machine>[store.require(names.first)],
        setup.update,
      );
    case 'check':
      final List<MachineCheck> checks = await checkMachine(
        machineLinks,
        store.require(names.single),
      );
      for (final MachineCheck check in checks) {
        stdout.writeln('[${check.level.name.toUpperCase()}] ${check.text}');
      }
      return checks.any((MachineCheck it) => it.level == MachineCheckLevel.fail)
          ? 1
          : 0;
    case 'rename':
      final Machine machine = store.require(names.first);
      store.save(machine.copyWith(name: names[1]));
      stdout.writeln('[OK] ${machine.name} is now ${names[1]}');
      return 0;
    case 'remove':
      final Machine machine = store.require(names.single);
      store.remove(machine.id);
      stdout.writeln('[OK] Removed ${machine.name}');
      return 0;
    case 'copy':
      return _copy(
        parseServer(names.single, store, passthroughService.effectiveConsumer),
        to:
            options['--to'] ??
            (throw const FormatException('Name the target with --to.')),
        name: options['--as'],
      );
  }
  throw FormatException('Unknown machine command: ${args.first}');
}

/// Updates every one of [machines] that can be reached.
Future<int> updateMachines(
  Iterable<Machine> machines,
  Future<void> Function(Machine) update,
) async {
  int code = 0;
  for (final Machine machine in machines) {
    try {
      await update(machine);
      stdout.writeln('[OK] ${machine.name} runs this Multiplexor');
    } catch (error) {
      final String text = projectErrorText(error);
      stderr.writeln(
        '[ERROR] ${text.contains(machine.name) ? text : '${machine.name}: $text'}',
      );
      code = 1;
    }
  }
  return code;
}

/// Reads `lobby`, `fabric/lobby`, `pc:lobby` or `pc:fabric/lobby`. Machines go
/// by their name or ID, servers without a platform are on [active].
ServerId parseServer(String text, MachineStore store, ConsumerProfile active) {
  final int colon = text.indexOf(':');
  final String machine = colon < 0 ? localMachine : text.substring(0, colon);
  final String server = text.substring(colon + 1);
  final ServerId id =
      ServerId.tryParse(
        server.contains('/') ? server : '${active.shortName}/$server',
      ) ??
      (throw FormatException('Not a server: $text'));
  return ServerId(
    id.profile,
    id.name,
    machine: machine == localMachine ? null : store.require(machine).id,
  );
}

Future<int> _copy(ServerId from, {required String to, String? name}) async {
  final String title =
      'Copying ${from.name} to '
      '${to == localMachine ? thisMachineName : machineLinks.store.require(to).name}';
  int shown = -1;
  final CopiedServer copied;
  try {
    copied =
        await ServerCopier(
          machineLinks,
          NativeCommandService(
            context: appContext,
            consumerService: consumerService,
          ),
        ).copy(
          from,
          to: to,
          name: name,
          onProgress: (CopyProgress progress) {
            final int percent = (progress.fraction * 100).floor();
            if (!stderr.hasTerminal || percent == shown) return;
            shown = percent;
            stderr.write('\r$title  $percent%');
          },
        );
  } finally {
    if (shown >= 0) stderr.writeln();
  }
  stdout.writeln('[OK] Copied as ${copied.name}, port ${copied.port}');
  if (copied.warning case final String warning) {
    stderr.writeln('[WARN] $warning');
  }
  return 0;
}

/// Runs [args] with the Multiplexor of [selector] instead of this one.
Future<int> runOnMachine(String selector, List<String> args) {
  final Machine machine = machineLinks.store.require(selector);
  return machineLinks.ssh.runAttached(machine, <String>[
    if (appContext.requestedConsumer != null) ...<String>[
      '--consumer',
      appContext.requestedConsumer!.shortName,
    ],
    ...args,
  ], terminal: stdin.hasTerminal && stdout.hasTerminal);
}
