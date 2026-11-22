import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

final class PterodactylSmbCommandResult {
  const PterodactylSmbCommandResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    this.timedOut = false,
  });

  final int exitCode;
  final String stdout;
  final String stderr;

  /// True when [PterodactylSmbProcessRunner.runWatched] stopped the command
  /// because it reported no progress within its inactivity timeout.
  final bool timedOut;

  String get diagnostic {
    final String raw = stderr.trim().isNotEmpty ? stderr.trim() : stdout.trim();
    final String text = raw
        .replaceAll(
          RegExp(r'\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07]*(?:\x07|\x1b\\))'),
          '',
        )
        .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'), '');
    return text.length <= 1000 ? text : '${text.substring(0, 1000)}...';
  }
}

abstract interface class PterodactylSmbProcessHandle {
  int get pid;

  String get diagnostic;

  Future<int?> waitForExit(Duration timeout);

  bool kill([ProcessSignal signal = ProcessSignal.sigterm]);
}

/// Decides whether one output line shows that a watched command advanced.
typedef PterodactylSmbProgressFilter =
    bool Function(String line, {required bool stderr});

abstract interface class PterodactylSmbProcessRunner {
  Future<PterodactylSmbCommandResult> run(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    String? stdinText,
  });

  /// Runs a long transfer and stops it once [isProgress] has accepted no
  /// output line for [inactivityTimeout]. stdout is kept whole; stderr keeps
  /// only its most recent output.
  Future<PterodactylSmbCommandResult> runWatched(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    required Duration inactivityTimeout,
    required PterodactylSmbProgressFilter isProgress,
  });

  Future<PterodactylSmbProcessHandle> start(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    bool detached = false,
  });

  Future<bool> executableExists(String executable);

  Future<String?> describeProcess(int pid);

  bool killPid(int pid, [ProcessSignal signal = ProcessSignal.sigterm]);
}

final class DartIoPterodactylSmbProcessRunner
    implements PterodactylSmbProcessRunner {
  const DartIoPterodactylSmbProcessRunner();

  @override
  Future<PterodactylSmbCommandResult> run(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    String? stdinText,
  }) async {
    try {
      if (stdinText != null) {
        final Process process = await Process.start(
          executable,
          arguments,
          environment: environment,
          includeParentEnvironment: true,
          mode: ProcessStartMode.normal,
          runInShell: false,
        );
        final Future<String> stdout = utf8.decoder.bind(process.stdout).join();
        final Future<String> stderr = utf8.decoder.bind(process.stderr).join();
        process.stdin.write(stdinText);
        process.stdin.write('\n');
        await process.stdin.close();
        final int exitCode = await process.exitCode;
        return PterodactylSmbCommandResult(
          exitCode: exitCode,
          stdout: await stdout,
          stderr: await stderr,
        );
      }
      final ProcessResult result = await Process.run(
        executable,
        arguments,
        environment: environment,
        includeParentEnvironment: true,
        runInShell: false,
      );
      return PterodactylSmbCommandResult(
        exitCode: result.exitCode,
        stdout: result.stdout.toString(),
        stderr: result.stderr.toString(),
      );
    } on ProcessException catch (error) {
      return PterodactylSmbCommandResult(
        exitCode: 127,
        stdout: '',
        stderr: error.message,
      );
    }
  }

  @override
  Future<PterodactylSmbCommandResult> runWatched(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    required Duration inactivityTimeout,
    required PterodactylSmbProgressFilter isProgress,
  }) async {
    final Process process;
    try {
      process = await Process.start(
        executable,
        arguments,
        environment: environment,
        includeParentEnvironment: true,
        mode: ProcessStartMode.normal,
        runInShell: false,
      );
    } on ProcessException catch (error) {
      return PterodactylSmbCommandResult(
        exitCode: 127,
        stdout: '',
        stderr: error.message,
      );
    }
    await process.stdin.close();
    bool timedOut = false;
    Timer? forceKill;
    Timer? idle;
    void arm() {
      idle?.cancel();
      idle = Timer(inactivityTimeout, () {
        timedOut = true;
        process.kill();
        forceKill = Timer(_watchedKillGrace, () {
          process.kill(ProcessSignal.sigkill);
        });
      });
    }

    final StringBuffer stdoutText = StringBuffer();
    final _OutputTail stderrTail = _OutputTail(_watchedStderrLimit);
    void observe(String line, {required bool stderr}) {
      if (!timedOut && isProgress(line, stderr: stderr)) arm();
    }

    arm();
    final Completer<void> stdoutDone = Completer<void>();
    final Completer<void> stderrDone = Completer<void>();
    final StreamSubscription<String> stdoutLines = process.stdout
        .transform(utf8.decoder)
        .map((String chunk) {
          stdoutText.write(chunk);
          return chunk;
        })
        .transform(const LineSplitter())
        .listen(
          (String line) => observe(line, stderr: false),
          onDone: stdoutDone.complete,
          onError: (Object _) {},
        );
    final StreamSubscription<String> stderrLines = process.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (String line) {
            stderrTail.add(line);
            observe(line, stderr: true);
          },
          onDone: stderrDone.complete,
          onError: (Object _) {},
        );
    try {
      final int exitCode = await process.exitCode;
      // A grandchild that inherited the pipes must not hold the result open.
      await Future.wait<void>(<Future<void>>[
        stdoutDone.future,
        stderrDone.future,
      ]).timeout(_watchedDrainGrace, onTimeout: () => <void>[]);
      return PterodactylSmbCommandResult(
        exitCode: exitCode,
        stdout: stdoutText.toString(),
        stderr: stderrTail.toString(),
        timedOut: timedOut,
      );
    } finally {
      idle?.cancel();
      forceKill?.cancel();
      await stdoutLines.cancel();
      await stderrLines.cancel();
    }
  }

  @override
  Future<PterodactylSmbProcessHandle> start(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
    bool detached = false,
  }) async {
    final Process process = await Process.start(
      executable,
      arguments,
      environment: environment,
      includeParentEnvironment: true,
      mode: detached ? ProcessStartMode.detached : ProcessStartMode.normal,
      runInShell: false,
    );
    return _DartIoPterodactylSmbProcessHandle(process, detached: detached);
  }

  @override
  Future<bool> executableExists(String executable) async {
    if (executable.contains(Platform.pathSeparator)) {
      return File(executable).existsSync();
    }
    final String locator = Platform.isWindows ? 'where.exe' : 'which';
    final PterodactylSmbCommandResult result = await run(locator, <String>[
      executable,
    ]);
    return result.exitCode == 0 && result.stdout.trim().isNotEmpty;
  }

  @override
  Future<String?> describeProcess(int pid) async {
    if (pid <= 0) return null;
    if (Platform.isWindows) {
      final PterodactylSmbCommandResult
      result = await run('powershell.exe', <String>[
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        '(Get-CimInstance Win32_Process -Filter "ProcessId=$pid").CommandLine',
      ]);
      if (result.exitCode != 0 || result.stdout.trim().isEmpty) return null;
      return result.stdout.trim();
    }
    final PterodactylSmbCommandResult result = await run('ps', <String>[
      '-p',
      '$pid',
      '-o',
      'command=',
    ]);
    if (result.exitCode != 0 || result.stdout.trim().isEmpty) return null;
    return result.stdout.trim();
  }

  @override
  bool killPid(int pid, [ProcessSignal signal = ProcessSignal.sigterm]) =>
      Process.killPid(pid, signal);
}

const Duration _watchedKillGrace = Duration(seconds: 5);
const Duration _watchedDrainGrace = Duration(seconds: 2);
const int _watchedStderrLimit = 64 * 1024;

/// Keeps the newest lines within a character budget; failures are explained
/// by the last lines a command printed, not the first.
final class _OutputTail {
  _OutputTail(this._limit);

  final int _limit;
  final ListQueue<String> _lines = ListQueue<String>();
  int _length = 0;

  void add(String line) {
    _lines.add(line);
    _length += line.length + 1;
    while (_length > _limit && _lines.length > 1) {
      _length -= _lines.removeFirst().length + 1;
    }
  }

  @override
  String toString() => _lines.isEmpty ? '' : '${_lines.join('\n')}\n';
}

final class _DartIoPterodactylSmbProcessHandle
    implements PterodactylSmbProcessHandle {
  _DartIoPterodactylSmbProcessHandle(this._process, {required bool detached})
    : _detached = detached {
    if (!detached) {
      _capture(_process.stdout);
      _capture(_process.stderr);
    }
  }

  static const int _diagnosticLimit = 8192;

  final Process _process;
  final bool _detached;
  final StringBuffer _diagnostics = StringBuffer();

  @override
  int get pid => _process.pid;

  @override
  String get diagnostic => _diagnostics.toString().trim();

  void _capture(Stream<List<int>> source) {
    source.transform(utf8.decoder).listen((String chunk) {
      final int remaining = _diagnosticLimit - _diagnostics.length;
      if (remaining <= 0) return;
      _diagnostics.write(
        chunk.length <= remaining ? chunk : chunk.substring(0, remaining),
      );
    });
  }

  @override
  Future<int?> waitForExit(Duration timeout) async {
    if (_detached) return _waitForDetachedExit(timeout);
    final Object result = await Future.any<Object>(<Future<Object>>[
      _process.exitCode,
      Future<void>.delayed(timeout).then<Object>((void _) => _stillRunning),
    ]);
    return identical(result, _stillRunning) ? null : result as int;
  }

  Future<int?> _waitForDetachedExit(Duration timeout) async {
    final Stopwatch stopwatch = Stopwatch()..start();
    do {
      if (!await _detachedProcessIsRunning()) return 0;
      if (timeout == Duration.zero) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    } while (stopwatch.elapsed < timeout);
    return null;
  }

  Future<bool> _detachedProcessIsRunning() async {
    try {
      if (Platform.isWindows) {
        final ProcessResult result =
            await Process.run('powershell.exe', <String>[
              '-NoLogo',
              '-NoProfile',
              '-NonInteractive',
              '-Command',
              r'if (Get-Process -Id $args[0] -ErrorAction SilentlyContinue) '
                  r'{ exit 0 } else { exit 1 }',
              '${_process.pid}',
            ], runInShell: false);
        return result.exitCode == 0;
      }
      final ProcessResult result = await Process.run('ps', <String>[
        '-p',
        '${_process.pid}',
        '-o',
        'pid=',
      ], runInShell: false);
      return result.exitCode == 0 && result.stdout.toString().trim().isNotEmpty;
    } on ProcessException {
      // Conservatively retain ownership when a platform process inspector is
      // unavailable. The service performs a second command-line ownership
      // check before treating this PID as a healthy mount or terminating it.
      return true;
    }
  }

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      _process.kill(signal);
}

const Object _stillRunning = Object();
