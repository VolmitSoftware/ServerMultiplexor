import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'machine.dart';
import 'machine_connection.dart';
import 'machine_store.dart';

/// Builds and starts the `ssh` commands that reach a machine.
final class MachineSsh {
  const MachineSsh(
    this.knownHosts, {
    this.program = 'ssh',
    this.copyProgram = 'scp',
  });

  final File knownHosts;
  final String program;
  final String copyProgram;

  /// The arguments that run [command] on the machine with [id]. With
  /// [terminal], it gets this terminal and the machine may ask for a password.
  List<String> arguments(
    String id,
    MachineAddress address,
    String command, {
    bool terminal = false,
  }) => <String>[
    terminal ? '-t' : '-T',
    '-o',
    // Leaves out the line about the closed connection after every console.
    terminal ? 'LogLevel=ERROR' : 'BatchMode=yes',
    ...pinned(id),
    ...route(address),
    address.target,
    command,
  ];

  /// A shared connection from the user's SSH configuration would skip the
  /// check of the host key.
  static const List<String> ownConnection = <String>[
    '-o',
    'ControlMaster=no',
    '-o',
    'ControlPath=none',
  ];

  /// Accepts only the host key saved for [id].
  List<String> pinned(String id) => <String>[
    ...ownConnection,
    '-o',
    'ConnectTimeout=10',
    '-o',
    'ServerAliveInterval=10',
    '-o',
    'ServerAliveCountMax=3',
    '-o',
    'StrictHostKeyChecking=yes',
    '-o',
    'UserKnownHostsFile="${knownHosts.path}"',
    '-o',
    'HostKeyAlias=${MachineStore.hostKeyAlias(id)}',
  ];

  static List<String> route(MachineAddress address, {String portFlag = '-p'}) =>
      <String>[
        if (address.identityFile case final String key) ...<String>[
          '-i',
          key,
          '-o',
          'IdentitiesOnly=yes',
        ],
        if (address.port case final int port) ...<String>[portFlag, '$port'],
      ];

  /// `scp` separates host and path with a colon, so IPv6 needs brackets.
  static String copyHost(String target) {
    final int host = target.lastIndexOf('@') + 1;
    return target.contains(':', host)
        ? '${target.substring(0, host)}[${target.substring(host)}]'
        : target;
  }

  /// The host name behind the target, with aliases of the SSH configuration
  /// resolved. Null when `ssh` cannot tell.
  Future<String?> hostName(MachineAddress address) async {
    final ProcessResult result = await Process.run(program, <String>[
      '-G',
      ...route(address),
      address.target,
    ]);
    return RegExp(
      r'^hostname (.+)$',
      multiLine: true,
    ).firstMatch('${result.stdout}')?[1]?.trim();
  }

  /// The command line that starts Multiplexor over there. [words] must be
  /// free of characters a shell treats specially.
  static String multiplexor(Machine machine, List<String> words) {
    final String command = <String>[
      machine.executable,
      '--root',
      machine.root,
      ...words,
    ].join(' ');
    // Only a login shell has the PATH that finds tmux and Homebrew.
    return machine.system == MachineSystem.windows
        ? command
        : "exec \$SHELL -lc 'exec $command'";
  }

  /// Any arguments as one word that survives `sh`, `cmd.exe` and PowerShell.
  static String encodeArguments(List<String> arguments) =>
      base64Url.encode(utf8.encode(jsonEncode(arguments)));

  static List<String> decodeArguments(String word) {
    final Object? value = jsonDecode(utf8.decode(base64Url.decode(word)));
    if (value is List<Object?> && value.every((Object? it) => it is String)) {
      return value.cast<String>();
    }
    throw const FormatException('Invalid encoded arguments');
  }

  Future<MachineChannel> open(Machine machine) async => _SshChannel(
    machine,
    await Process.start(
      program,
      arguments(
        machine.id,
        machine.address,
        multiplexor(machine, const <String>['serve']),
      ),
    ),
  );

  /// Runs Multiplexor with [args] on [machine] in place of this program. Only
  /// with [terminal] can it draw a console or ask questions.
  Future<int> runAttached(
    Machine machine,
    List<String> args, {
    bool terminal = true,
  }) async {
    final Process process = await Process.start(
      program,
      arguments(
        machine.id,
        machine.address,
        multiplexor(machine, <String>['exec', encodeArguments(args)]),
        terminal: terminal,
      ),
      mode: ProcessStartMode.inheritStdio,
    );
    return process.exitCode;
  }

  /// What `ssh` or the remote shell said about a failure, in plain words.
  static String explain(String name, int exitCode, String errors) {
    final List<String> lines = <String>[
      for (final String line in const LineSplitter().convert(errors))
        if (line.trim().isNotEmpty && !line.startsWith('Warning:')) line.trim(),
    ];
    final String text = lines.join('\n').toLowerCase();
    if (text.contains('host key verification failed') ||
        text.contains('identification has changed')) {
      return 'The host key of $name changed';
    }
    if (text.contains('permission denied')) {
      return '$name refused the SSH login';
    }
    if (exitCode == 127 ||
        text.contains('is not recognized') ||
        text.contains('no such file or directory')) {
      return 'Multiplexor is missing on $name';
    }
    if (lines.isEmpty) return '$name closed the connection';
    return lines.last.replaceFirst(RegExp('^ssh: '), '');
  }
}

final class _SshChannel implements MachineChannel {
  _SshChannel(this._machine, this._process) {
    // A dropped connection breaks the pipe; the reader reports why.
    _process.stdin.done.ignore();
    _errors = _process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .fold<String>('', (String kept, String chunk) {
          final String all = kept + chunk;
          return all.length > _maxErrors
              ? all.substring(all.length - _maxErrors)
              : all;
        });
    _errors.ignore();
  }

  static const int _maxErrors = 16 * 1024;

  final Machine _machine;
  final Process _process;
  late final Future<String> _errors;

  @override
  Stream<List<int>> get input => _process.stdout;

  @override
  void send(Uint8List bytes) => _process.stdin.add(bytes);

  @override
  Future<String> get problem async =>
      MachineSsh.explain(_machine.name, await _process.exitCode, await _errors);

  @override
  Future<void> close() async {
    _process.stdin.close().ignore();
    // `serve` sees the end of its input even when `ssh` is gone.
    await _process.exitCode.timeout(
      const Duration(milliseconds: 300),
      onTimeout: () {
        _process.kill();
        return _process.exitCode;
      },
    );
  }
}
