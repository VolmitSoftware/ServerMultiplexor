import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../projects/project_files.dart';
import 'machine.dart';

/// The machines added to this workspace and their pinned SSH host keys.
final class MachineStore {
  MachineStore(String metadataDirectory)
    : file = File(p.join(metadataDirectory, 'machines.json')),
      knownHosts = File(p.join(metadataDirectory, 'machine-known-hosts'));

  final File file;
  final File knownHosts;

  List<Machine> list() {
    if (!file.existsSync()) return <Machine>[];
    final Object? data = jsonDecode(file.readAsStringSync());
    if (data is! Map<String, Object?> ||
        data['schema_version'] != 1 ||
        data['machines'] is! List<Object?>) {
      throw FormatException('Invalid machine list: ${file.path}');
    }
    final List<Machine> machines = <Machine>[];
    for (final Object? item in data['machines']! as List<Object?>) {
      if (item is! Map<String, Object?>) {
        throw FormatException('Invalid machine list: ${file.path}');
      }
      final Machine machine = Machine.fromJson(item);
      if (machines.any((Machine other) => _clash(machine, other))) {
        throw FormatException('Machine listed twice: ${machine.name}');
      }
      machines.add(machine);
    }
    return machines;
  }

  /// The machine with this ID or name, in any letter case.
  Machine? find(String selector) {
    final String wanted = selector.trim().toLowerCase();
    final List<Machine> machines = list();
    return machines.where((Machine item) => item.id == wanted).firstOrNull ??
        machines
            .where((Machine item) => item.name.toLowerCase() == wanted)
            .firstOrNull;
  }

  Machine require(String selector) {
    final Machine? machine = find(selector);
    if (machine != null) return machine;
    final List<String> names = <String>[
      for (final Machine item in list()) item.name,
    ];
    throw FormatException(
      names.isEmpty
          ? 'No machines added yet. Use machine add <name> <user@host>.'
          : 'Unknown machine: $selector. Available: ${names.join(', ')}',
    );
  }

  /// Adds [machine] or replaces the entry with its ID.
  void save(Machine machine) {
    final List<Machine> machines = list();
    final int index = machines.indexWhere(
      (Machine item) => item.id == machine.id,
    );
    if (machines.any(
      (Machine item) =>
          item.id != machine.id &&
          item.name.toLowerCase() == machine.name.toLowerCase(),
    )) {
      throw FormatException('A machine named ${machine.name} already exists.');
    }
    if (index < 0) {
      machines.add(machine);
    } else {
      machines[index] = machine;
    }
    _write(machines);
  }

  void remove(String id) {
    _write(list()..removeWhere((Machine item) => item.id == id));
    _writeKnownHosts(
      _knownHostLines().where((String line) => !_isFor(line, id)),
    );
  }

  /// The name the host key of [id] is stored under. It does not depend on the
  /// address, so a machine may change its address.
  static String hostKeyAlias(String id) => 'multiplexor-$id';

  bool isTrusted(String id) =>
      _knownHostLines().any((String line) => _isFor(line, id));

  /// Pins [keys], the `type base64` halves of known_hosts lines, for [id].
  void trust(String id, Iterable<String> keys) => _writeKnownHosts(<String>[
    ..._knownHostLines().where((String line) => !_isFor(line, id)),
    for (final String key in keys) '${hostKeyAlias(id)} $key',
  ]);

  static bool _clash(Machine left, Machine right) =>
      left.id == right.id ||
      left.name.toLowerCase() == right.name.toLowerCase();

  static bool _isFor(String line, String id) =>
      line.split(' ').first == hostKeyAlias(id);

  List<String> _knownHostLines() => knownHosts.existsSync()
      ? knownHosts
            .readAsLinesSync()
            .where((String line) => line.trim().isNotEmpty)
            .toList()
      : <String>[];

  void _write(List<Machine> machines) => projectAtomicJson(
    file,
    <String, Object?>{
      'schema_version': 1,
      'machines': <Object?>[for (final Machine item in machines) item.toJson()],
    },
  );

  void _writeKnownHosts(Iterable<String> lines) {
    knownHosts.parent.createSync(recursive: true);
    final File pending = File('${knownHosts.path}.$pid.tmp')
      ..writeAsStringSync(
        lines.map((String line) => '$line\n').join(),
        flush: true,
      );
    pending.renameSync(knownHosts.path);
  }
}
