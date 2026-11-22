import 'dart:io';

import 'package:path/path.dart' as p;

/// A private tmux server for one test. Every `tmux` call the service makes is
/// routed to its own socket, so tests never see or touch the user's sessions.
class RealTmux {
  RealTmux._(this.socket, this.configPath);

  static int _counter = 0;

  /// Returns null when tmux is unavailable (Windows, or not installed).
  static Future<RealTmux?> start(Directory root, {String config = ''}) async {
    if (Platform.isWindows) return null;
    try {
      final ProcessResult version = await Process.run('tmux', <String>['-V']);
      if (version.exitCode != 0) return null;
    } on ProcessException {
      return null;
    }
    final File file = File(p.join(root.path, 'tmux-test.conf'))
      ..writeAsStringSync(config);
    return RealTmux._('mx-test-$pid-${_counter++}', file.path);
  }

  final String socket;
  final String configPath;
  final List<List<String>> calls = <List<String>>[];

  Future<ProcessResult> run(String executable, List<String> args) {
    if (executable != 'tmux') return Process.run(executable, args);
    calls.add(args);
    return tmux(args);
  }

  Future<ProcessResult> tmux(List<String> args) =>
      Process.run('tmux', <String>['-L', socket, '-f', configPath, ...args]);

  Future<bool> hasSession(String name) async =>
      (await tmux(<String>['has-session', '-t', '=$name'])).exitCode == 0;

  Future<void> newSession(String name, String command) async {
    final ProcessResult result = await tmux(<String>[
      'new-session',
      '-d',
      '-s',
      name,
      command,
    ]);
    if (result.exitCode != 0) {
      throw StateError('tmux new-session $name failed: ${result.stderr}');
    }
  }

  /// Stops the server and removes its socket file, which tmux leaves behind.
  Future<void> kill() async {
    await tmux(<String>['kill-server']);
    final String uid = (await Process.run('id', <String>[
      '-u',
    ])).stdout.toString().trim();
    final String base = Platform.environment['TMUX_TMPDIR'] ?? '/tmp';
    try {
      File(p.join(base, 'tmux-$uid', socket)).deleteSync();
    } on FileSystemException {
      // The server never started, or tmux removed it.
    }
  }
}
