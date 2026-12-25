import 'dart:io';

import 'package:path/path.dart' as p;

enum MachineSystem {
  linux('Linux'),
  macos('macOS'),
  windows('Windows');

  const MachineSystem(this.label);

  final String label;

  static MachineSystem? parse(Object? value) =>
      values.where((MachineSystem system) => system.name == value).firstOrNull;

  p.Context get paths => this == windows ? p.windows : p.posix;
}

/// How `ssh` reaches a machine. The target is `host`, `user@host` or an alias
/// from the SSH configuration.
typedef MachineAddress = ({String target, int? port, String? identityFile});

/// The word for the computer this runs on wherever a machine is named.
const String localMachine = 'local';

/// Another computer whose Multiplexor this one controls over SSH.
final class Machine {
  Machine({
    required this.id,
    required this.name,
    required this.target,
    required this.system,
    required this.architecture,
    required this.root,
    required this.executable,
    this.port,
    this.identityFile,
  }) {
    if (!isValidId(id)) throw FormatException('Invalid machine ID: $id');
    final String? nameProblem = problemWithName(name);
    if (nameProblem != null) throw FormatException(nameProblem);
    if (!isValidTarget(target)) {
      throw const FormatException(
        'The SSH target must be a host, a host alias or user@host.',
      );
    }
    if (port != null && (port! < 1 || port! > 65535)) {
      throw const FormatException('The SSH port must be from 1 to 65535.');
    }
    final String? identity = identityFile;
    if (identity != null &&
        (!p.isAbsolute(identity) ||
            RegExp(r'[\x00-\x1f\x7f]').hasMatch(identity))) {
      throw const FormatException('The SSH key path must be absolute.');
    }
    for (final String path in <String>[root, executable]) {
      if (!system.paths.isAbsolute(path) || !isSafeRemotePath(path)) {
        throw FormatException(
          'Use an absolute path without spaces on the other machine: $path',
        );
      }
    }
  }

  factory Machine.fromJson(Map<String, Object?> json) {
    final MachineSystem? system = MachineSystem.parse(json['system']);
    if (system == null ||
        json['id'] is! String ||
        json['name'] is! String ||
        json['target'] is! String ||
        json['architecture'] is! String ||
        json['root'] is! String ||
        json['executable'] is! String ||
        json['port'] is! int? ||
        json['identity_file'] is! String?) {
      throw const FormatException('Invalid machine settings.');
    }
    return Machine(
      id: json['id']! as String,
      name: json['name']! as String,
      target: json['target']! as String,
      port: json['port'] as int?,
      identityFile: json['identity_file'] as String?,
      system: system,
      architecture: json['architecture']! as String,
      root: json['root']! as String,
      executable: json['executable']! as String,
    );
  }

  /// Part of the server identifiers; stays the same when [name] changes.
  final String id;
  final String name;

  /// What `ssh` connects to: `host`, `user@host` or an alias from its config.
  final String target;
  final int? port;
  final String? identityFile;
  final MachineSystem system;
  final String architecture;

  /// The Multiplexor workspace on the other machine.
  final String root;
  final String executable;

  MachineAddress get address =>
      (target: target, port: port, identityFile: identityFile);

  /// The host name without the login, for addresses players connect to.
  String get host => target.substring(target.lastIndexOf('@') + 1);

  static bool isValidId(String value) =>
      RegExp(r'^[a-z0-9][a-z0-9-]{0,31}$').hasMatch(value);

  static String? problemWithName(String value) {
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9 ._-]{0,31}$').hasMatch(value) ||
        value != value.trim()) {
      return 'Use up to 32 letters, numbers, spaces, dots, dashes or underscores.';
    }
    return value.toLowerCase() == localMachine ||
            value.toLowerCase() == thisMachineName.toLowerCase()
        ? '$value is this computer.'
        : null;
  }

  static bool isValidTarget(String value) => parseLogin(value)?.target == value;

  /// Reads `host`, `user@host` or `user@host:port`, null for anything else.
  /// The target loses the brackets of an IPv6 address: `ssh` wants none.
  static MachineAddress? parseLogin(String value) {
    final RegExpMatch? match = RegExp(
      r'^((?:\w[\w.-]*@)?'
      r'(?:\w[\w.-]*|\[[0-9A-Fa-f:.]+\]|[0-9A-Fa-f.]*:[0-9A-Fa-f.]*:[0-9A-Fa-f:.]*))'
      r'(?::(\d{1,5}))?$',
    ).firstMatch(value);
    if (match == null) return null;
    final int? port = match[2] == null ? null : int.parse(match[2]!);
    return port != null && (port < 1 || port > 65535)
        ? null
        : (
            target: match[1]!.replaceAll(RegExp(r'[\[\]]'), ''),
            port: port,
            identityFile: null,
          );
  }

  /// The name of [id], or the ID itself once that machine was removed.
  static String nameOf(Iterable<Machine> machines, String id) =>
      machines.where((Machine item) => item.id == id).firstOrNull?.name ?? id;

  /// Every shell on the other side passes such a path on without quotes.
  static bool isSafeRemotePath(String value) =>
      RegExp(r'^[A-Za-z0-9_./\\:+-]+$').hasMatch(value);

  /// A free ID made from [name].
  static String idFor(String name, Iterable<String> taken) {
    String base = name
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
        .replaceAll(RegExp(r'^-+|-+$'), '');
    if (base.isEmpty) base = 'machine';
    if (base.length > 28) base = base.substring(0, 28);
    final Set<String> used = <String>{...taken, localMachine};
    String id = base;
    for (int number = 2; used.contains(id); number++) {
      id = '$base-$number';
    }
    return id;
  }

  Machine copyWith({String? name, String? executable, String? architecture}) =>
      Machine(
        id: id,
        name: name ?? this.name,
        target: target,
        port: port,
        identityFile: identityFile,
        system: system,
        architecture: architecture ?? this.architecture,
        root: root,
        executable: executable ?? this.executable,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'target': target,
    if (port != null) 'port': port,
    if (identityFile != null) 'identity_file': identityFile,
    'system': system.name,
    'architecture': architecture,
    'root': root,
    'executable': executable,
  };
}

/// The heading of the servers on this computer.
String get thisMachineName => Platform.isMacOS
    ? 'This Mac'
    : Platform.isWindows
    ? 'This PC'
    : 'This machine';
