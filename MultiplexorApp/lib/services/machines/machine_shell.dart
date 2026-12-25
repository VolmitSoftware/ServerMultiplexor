import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../utils/detached_process.dart';
import '../../utils/process_runner.dart';
import 'machine.dart';
import 'machine_ssh.dart';

/// What a machine proves its identity with.
typedef HostKeys = ({List<String> keys, String fingerprint});

/// Runs scripts on a machine that has no Multiplexor yet.
final class MachineShell {
  const MachineShell(this.ssh, this.id, this.address);

  final MachineSsh ssh;
  final String id;
  final MachineAddress address;

  MachineShell as(MachineAddress address) => MachineShell(ssh, id, address);

  /// Asks the machine for its host key without logging in. Going through
  /// `ssh` instead of `ssh-keyscan` honors aliases and jump hosts.
  Future<HostKeys> readHostKeys() async {
    final Directory temporary = await Directory.systemTemp.createTemp(
      'multiplexor-host-key-',
    );
    try {
      final File found = File(p.join(temporary.path, 'known_hosts'));
      final CapturedResult result = await _run(ssh.program, <String>[
        '-T',
        '-o',
        'BatchMode=yes',
        '-o',
        'ConnectTimeout=10',
        '-o',
        'PreferredAuthentications=none',
        '-o',
        'StrictHostKeyChecking=accept-new',
        '-o',
        'UserKnownHostsFile="${found.path}"',
        '-o',
        'HashKnownHosts=no',
        '-o',
        'HostKeyAlias=machine',
        ...MachineSsh.ownConnection,
        ...MachineSsh.route(address),
        address.target,
        'exit',
      ]);
      if (!found.existsSync()) {
        throw StateError(
          MachineSsh.explain(address.target, result.exitCode, result.stderr),
        );
      }
      final List<String> keys = <String>[
        for (final String line in found.readAsLinesSync())
          if (line.split(' ') case ['machine', final String type, final key])
            '$type $key',
      ];
      final CapturedResult printed = await _run('ssh-keygen', <String>[
        '-lf',
        found.path,
      ]);
      final RegExpMatch? fingerprint = RegExp(
        r'(SHA256:\S+).*\((\S+)\)',
      ).firstMatch(printed.stdout);
      if (keys.isEmpty || fingerprint == null) {
        throw StateError('${address.target} sent no usable host key');
      }
      return (keys: keys, fingerprint: '${fingerprint[2]} ${fingerprint[1]}');
    } finally {
      await temporary.delete(recursive: true);
    }
  }

  /// Runs [script] with `sh` in the PATH of a login shell.
  Future<CapturedResult> posix(String script) => _run(
    ssh.program,
    ssh.arguments(id, address, "exec \$SHELL -lc 'exec sh -s'"),
    input: script,
  );

  /// Runs [script] with Windows PowerShell.
  Future<CapturedResult> powershell(String script) {
    final String encoded = encodePowerShell(
      "\$ProgressPreference = 'SilentlyContinue'\n"
      "\$ErrorActionPreference = 'Stop'\n$script",
    );
    return _run(
      ssh.program,
      ssh.arguments(
        id,
        address,
        'powershell -NoProfile -NonInteractive -EncodedCommand $encoded',
      ),
    );
  }

  Future<CapturedResult> plain(String command) =>
      _run(ssh.program, ssh.arguments(id, address, command));

  /// Copies [file] to [remotePath], which must not need quoting.
  Future<void> copy(File file, String remotePath) async {
    final CapturedResult result = await _run(ssh.copyProgram, <String>[
      '-q',
      '-o',
      'BatchMode=yes',
      ...ssh.pinned(id),
      ...MachineSsh.route(address, portFlag: '-P'),
      file.path,
      '${MachineSsh.copyHost(address.target)}:${remotePath.replaceAll(r'\', '/')}',
    ], timeout: const Duration(minutes: 30));
    if (!result.success) {
      throw StateError('Copying failed: ${result.stderr.trim()}');
    }
  }

  static Future<CapturedResult> _run(
    String program,
    List<String> arguments, {
    String? input,
    Duration timeout = const Duration(minutes: 10),
  }) async {
    final Process process = await Process.start(program, arguments);
    process.stdin.done.ignore();
    if (input != null) process.stdin.write(input);
    process.stdin.close().ignore();
    final Future<String> output = _text(process.stdout);
    final Future<String> errors = _text(process.stderr);
    final int code = await process.exitCode.timeout(
      timeout,
      onTimeout: () {
        process.kill();
        throw TimeoutException('No answer after ${timeout.inMinutes} minutes');
      },
    );
    return CapturedResult(
      exitCode: code,
      stdout: await output,
      stderr: await errors,
    );
  }

  static Future<String> _text(Stream<List<int>> stream) =>
      stream.transform(const Utf8Decoder(allowMalformed: true)).join();
}
