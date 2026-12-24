import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:dart_console/dart_console.dart';

import 'term_events.dart';
import 'windows_console.dart';

/// Owns the terminal for interactive UI: raw-mode reads, mouse reporting,
/// stale-input draining, and guaranteed cleanup.
///
/// dart_console raw mode uses VMIN=0/VTIME=1, so [stdin.readByteSync]
/// returns -1 after ~100ms of silence. That property powers both bare-ESC
/// disambiguation and [drainInput]. Windows has no VMIN/VTIME and its
/// dart_console raw mode does not even apply, so there [_readByte] goes
/// through [WindowsConsole], which reproduces the same idle tick from
/// console input records. Everything below that one method is shared.
class TermIo {
  TermIo._();

  static final TermIo instance = TermIo._();

  /// Clears drag/any-motion modes left by an interrupted older session, then
  /// enables click reporting (`?1000`) and SGR coordinates (`?1006`). Motion
  /// is asked for separately, by the screens that react to it.
  static const String enableMouseSequence =
      '\x1B[?1003l\x1B[?1002l\x1B[?1000h\x1B[?1006h';

  /// Adds motion reports while a button is held (`?1002`), for a screen that
  /// follows drags. Motion without a button stays silent.
  static const String enableDragSequence = '\x1B[?1002h';

  /// Reports every motion (`?1003`), for a screen that highlights what the
  /// pointer is over. Includes drags.
  static const String enableHoverSequence = '\x1B[?1003h';

  /// Pasted text arrives marked as such (`?2004`) instead of as typed keys.
  static const String enablePasteSequence = '\x1B[?2004h';
  static const String disablePasteSequence = '\x1B[?2004l';

  /// Tears the modes back down in reverse of [enableMouseSequence].
  static const String disableMouseSequence =
      '\x1B[?1006l\x1B[?1003l\x1B[?1002l\x1B[?1000l';

  final Console _console = Console();
  final TermEventParser _parser = TermEventParser();
  final List<TermEvent> _queue = <TermEvent>[];
  bool _rawMode = false;
  bool _mouseEnabled = false;
  final List<StreamSubscription<ProcessSignal>> _signalSubs =
      <StreamSubscription<ProcessSignal>>[];
  int _signalExitDeferrals = 0;
  final List<void Function()> _signalExitHooks = <void Function()>[];

  void deferSignalExit() => _signalExitDeferrals++;

  /// Runs [hook] before a signal handler exits the process. Hooks must be
  /// synchronous: exit() follows them in the same turn. Returns the remover.
  void Function() addSignalExitHook(void Function() hook) {
    _signalExitHooks.add(hook);
    return () => _signalExitHooks.remove(hook);
  }

  /// Runs and drops every exit hook. For signal handlers about to exit.
  void runSignalExitHooks() {
    final List<void Function()> hooks = List<void Function()>.of(
      _signalExitHooks,
    );
    _signalExitHooks.clear();
    for (final void Function() hook in hooks) {
      try {
        hook();
      } catch (_) {
        // One failing cleanup must not keep the others from running.
      }
    }
  }

  void resumeSignalExit() {
    if (_signalExitDeferrals > 0) _signalExitDeferrals--;
  }

  /// True while the app is drawing on the alternate screen buffer. Set by
  /// whoever wrote `\x1B[?1049h` so [restoreTerminal] — and therefore the
  /// signal handlers installed by [installSignalRestore] — hands the primary
  /// screen back instead of leaving the user staring at a dead dashboard.
  bool altScreenActive = false;

  bool get hasTerminal => stdin.hasTerminal && stdout.hasTerminal;

  /// The silence after which [_readByte] reports an idle tick, matching the
  /// VTIME=1 deciseconds the POSIX path gets from termios.
  static const Duration _idleTick = Duration(milliseconds: 100);

  /// True when the console has to be driven through Win32 rather than
  /// dart_console and termios.
  bool get _viaWindows => WindowsConsole.instance.isUsable;

  void setRawMode(bool enabled) {
    if (_rawMode == enabled || !hasTerminal) {
      return;
    }
    _rawMode = enabled;
    if (_viaWindows) {
      if (enabled) {
        WindowsConsole.instance.enterRawMode();
      } else {
        WindowsConsole.instance.exitRawMode();
      }
      return;
    }
    _console.rawMode = enabled;
  }

  /// One input byte, or -1 once [_idleTick] passes with none.
  ///
  /// Raw mode has to be on: on POSIX that is what makes the read time out
  /// rather than block, and on Windows it is what stops the console host
  /// from swallowing keys into a line buffer first.
  int _readByte() {
    if (_viaWindows) {
      return WindowsConsole.instance.readByte(_idleTick);
    }
    final Stopwatch read = Stopwatch()..start();
    final int byte = stdin.readByteSync();
    if (byte >= 0 ||
        read.elapsedMilliseconds >= _instantRead.inMilliseconds ||
        IOOverrides.current != null) {
      _instantReads = 0;
      return byte;
    }
    if (++_instantReads < _hungUpReads) return byte;
    _instantReads = 0;
    throw const TermInputUnavailable();
  }

  /// A hung-up terminal reads empty at once instead of after [_idleTick].
  /// A blocking loop has to end there, or the SIGHUP handler never runs.
  static const Duration _instantRead = Duration(milliseconds: 50);
  static const int _hungUpReads = 20;
  int _instantReads = 0;

  bool _pasteEnabled = false;

  void enablePaste() {
    if (!hasTerminal) return;
    _pasteEnabled = true;
    stdout.write(enablePasteSequence);
  }

  void disablePaste() {
    if (!_pasteEnabled) return;
    _pasteEnabled = false;
    if (stdout.hasTerminal) stdout.write(disablePasteSequence);
  }

  void enableMouse({bool drag = false, bool hover = false}) {
    if (!hasTerminal) {
      return;
    }
    // Always re-write the enable sequence, even when the flag says mouse is
    // already on: external programs that share the tty (tmux console
    // attach/detach, subprocess cleanup) can reset tracking modes behind
    // our back, and the sequence is idempotent.
    _mouseEnabled = true;
    WindowsConsole.instance
      ..mouseReporting = true
      ..mouseDrag = drag || hover
      ..mouseHover = hover;
    stdout.write(enableMouseSequence);
    if (drag) stdout.write(enableDragSequence);
    if (hover) stdout.write(enableHoverSequence);
  }

  void disableMouse() {
    if (!_mouseEnabled) {
      return;
    }
    _mouseEnabled = false;
    WindowsConsole.instance.mouseReporting = false;
    if (stdout.hasTerminal) {
      stdout.write(disableMouseSequence);
    }
  }

  void hideCursor() {
    if (stdout.hasTerminal) {
      _console.hideCursor();
    }
  }

  void showCursor() {
    if (stdout.hasTerminal) {
      _console.showCursor();
    }
  }

  /// Whether an event is already waiting for the next read.
  bool get hasInput => _queue.isNotEmpty;

  /// Blocking read of the next input event. Requires raw mode.
  TermEvent readEvent() {
    while (true) {
      if (_queue.isNotEmpty) {
        return _queue.removeAt(0);
      }
      int byte;
      try {
        byte = _readByte();
      } on StdinException {
        throw const TermInputUnavailable();
      } on OSError {
        throw const TermInputUnavailable();
      }
      if (byte < 0) {
        final TermEvent? resolved = _parser.timeout();
        if (resolved != null) {
          _queue.add(resolved);
        }
        continue;
      }
      _queue.addAll(_parser.add(byte));
    }
  }

  /// Like [readEvent], but returns null if no event arrives within [timeout]
  /// instead of blocking forever. Powers periodic refresh loops (e.g. the live
  /// dashboard) that must redraw on a timer while still handling keystrokes.
  /// Requires raw mode.
  TermEvent? readEventTimeout(Duration timeout) {
    if (_queue.isNotEmpty) {
      return _queue.removeAt(0);
    }
    final DateTime deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      int byte;
      try {
        byte = _readByte();
      } on StdinException {
        throw const TermInputUnavailable();
      } on OSError {
        throw const TermInputUnavailable();
      }
      if (byte < 0) {
        // VTIME=1 silence tick: resolve a pending bare-ESC, else keep waiting.
        final TermEvent? resolved = _parser.timeout();
        if (resolved != null) {
          return resolved;
        }
        continue;
      }
      _queue.addAll(_parser.add(byte));
      if (_queue.isNotEmpty) {
        return _queue.removeAt(0);
      }
    }
    return null;
  }

  _InputPump? _pump;
  Completer<void>? _inputWaiter;
  bool _pumpFailed = false;

  /// Moves stdin reads onto a helper isolate, so [readEventAsync] can wait
  /// for input without blocking this one. A blocking [readEventTimeout]
  /// stalls every subprocess exit and timer here until it returns.
  ///
  /// Requires raw mode, and [stopInputPump] before raw mode is left: a
  /// helper still reading in cooked mode would swallow the next prompt's
  /// line. Returns false where reads stay synchronous: the Windows console,
  /// whose reader state lives in this isolate, a stdin replaced by
  /// [IOOverrides], which another isolate cannot see, or no terminal at all.
  Future<bool> startInputPump() async {
    if (_pump != null) {
      return true;
    }
    if (!hasTerminal ||
        !_rawMode ||
        _viaWindows ||
        IOOverrides.current != null) {
      return false;
    }
    final _InputPump pump = _InputPump();
    _pumpFailed = false;
    pump.inbox.listen((Object? message) {
      if (message is SendPort) {
        pump.control.complete(message);
      } else if (message is int && message != _pumpFailedSignal) {
        _acceptPumped(message);
      } else {
        // A read error, or the exit notice (null) of a reader that stopped
        // or died. Unless stopInputPump asked for it, input is over.
        if (message == null) {
          pump.inbox.close();
          pump.exited.complete();
          if (!pump.control.isCompleted) {
            pump.control.completeError(StateError('stdin reader exited'));
          }
        }
        if (!pump.stopping) {
          _pumpFailed = true;
          _inputWaiter?.complete();
          _inputWaiter = null;
        }
      }
    });
    try {
      pump.isolate = await Isolate.spawn<SendPort>(
        _pumpStdin,
        pump.inbox.sendPort,
        onExit: pump.inbox.sendPort,
        debugName: 'stdin',
      );
      await pump.control.future;
    } on Object {
      pump.stopping = true;
      pump.inbox.close();
      return false;
    }
    _pump = pump;
    return true;
  }

  /// Stops the helper reader and waits for its last read to return. Input
  /// it forwarded that nobody consumed is dropped, as [drainInput] would.
  Future<void> stopInputPump() async {
    final _InputPump? pump = _pump;
    if (pump == null) {
      return;
    }
    _pump = null;
    pump.stopping = true;
    (await pump.control.future).send(null);
    try {
      // A raw-mode read returns within one idle tick.
      await pump.exited.future.timeout(const Duration(seconds: 1));
    } on TimeoutException {
      pump.isolate?.kill(priority: Isolate.immediate);
    }
    _parser.timeout();
    _queue.clear();
  }

  /// Like [readEventTimeout], but waits on the [startInputPump] reader
  /// without blocking, and also returns null as soon as [wake] completes.
  /// Without a running reader it is [readEventTimeout] itself.
  Future<TermEvent?> readEventAsync(
    Duration timeout, {
    Future<void>? wake,
  }) async {
    if (_queue.isNotEmpty) {
      return _queue.removeAt(0);
    }
    if (_pump == null) {
      return readEventTimeout(timeout);
    }
    if (_pumpFailed) {
      throw const TermInputUnavailable();
    }
    final Completer<void> waiter = Completer<void>();
    void release() {
      if (!waiter.isCompleted) waiter.complete();
    }

    _inputWaiter = waiter;
    final Timer timer = Timer(timeout, release);
    unawaited(wake?.then((_) => release()));
    await waiter.future;
    timer.cancel();
    if (identical(_inputWaiter, waiter)) {
      _inputWaiter = null;
    }
    if (_queue.isNotEmpty) {
      return _queue.removeAt(0);
    }
    if (_pumpFailed) {
      throw const TermInputUnavailable();
    }
    return null;
  }

  void _acceptPumped(int byte) {
    if (byte == _pumpIdle) {
      // The helper's VTIME silence tick: resolve a pending bare ESC.
      final TermEvent? resolved = _parser.timeout();
      if (resolved != null) _queue.add(resolved);
    } else {
      _queue.addAll(_parser.add(byte));
    }
    if (_queue.isNotEmpty) {
      final Completer<void>? waiter = _inputWaiter;
      _inputWaiter = null;
      if (waiter != null && !waiter.isCompleted) waiter.complete();
    }
  }

  /// Discards all pending input. Call after background work so keystrokes
  /// typed while the app was busy cannot trigger menu actions.
  void drainInput() {
    if (!hasTerminal) {
      return;
    }
    final bool wasRaw = _rawMode;
    setRawMode(true);
    try {
      while (true) {
        int byte;
        try {
          byte = _readByte();
        } catch (_) {
          break;
        }
        if (byte < 0) {
          break;
        }
        _parser.add(byte);
      }
      _parser.timeout();
      _queue.clear();
    } finally {
      if (!wasRaw) {
        setRawMode(false);
      }
    }
  }

  /// Reports the 1-based cursor position, or null if the terminal does not
  /// answer. Other events received while waiting (clicks, keys) are queued
  /// for the next [readEvent] rather than discarded. Requires raw mode.
  TermCursor? cursorPosition() {
    if (!hasTerminal) {
      return null;
    }
    stdout.write('\x1B[6n');
    final DateTime deadline = DateTime.now().add(
      const Duration(milliseconds: 600),
    );
    while (DateTime.now().isBefore(deadline)) {
      int byte;
      try {
        byte = _readByte();
      } catch (_) {
        return null;
      }
      if (byte < 0) {
        final TermEvent? resolved = _parser.timeout();
        if (resolved != null) _queue.add(resolved);
        continue;
      }
      for (final TermEvent event in _parser.add(byte)) {
        if (event.kind == TermEventKind.cursorReport) {
          return TermCursor(event.row, event.col);
        }
        _queue.add(event);
      }
    }
    return null;
  }

  /// Runs [operation] with keyboard echo suppressed, then discards anything
  /// typed while it ran. This is what keeps stray keypresses during builds,
  /// startups, and syncs from corrupting the UI or queueing menu actions.
  Future<T> shielded<T>(Future<T> Function() operation) async {
    if (!hasTerminal) {
      return operation();
    }
    try {
      stdin.echoMode = false;
    } catch (_) {}
    try {
      return await operation();
    } finally {
      drainInput();
      try {
        stdin.echoMode = true;
      } catch (_) {}
    }
  }

  /// Restores the terminal to a sane state and releases the signal watch
  /// so the VM can exit. Safe to call repeatedly.
  void restoreTerminal() {
    for (final StreamSubscription<ProcessSignal> sub in _signalSubs) {
      sub.cancel();
    }
    _signalSubs.clear();
    disableMouse();
    disablePaste();
    if (altScreenActive) {
      // Leave the alternate screen before anything else so the restored
      // primary screen keeps the scrollback the dashboard never touched.
      // Clearing the flag first keeps repeat calls from re-emitting it.
      altScreenActive = false;
      if (stdout.hasTerminal) {
        stdout.write('\x1B[?1049l');
      }
    }
    if (stdout.hasTerminal) {
      stdout.write('\x1B[0m');
      _console.showCursor();
    }
    setRawMode(false);
    try {
      stdin.echoMode = true;
    } catch (_) {}
    try {
      stdin.lineMode = true;
    } catch (_) {}
  }

  /// Restores the terminal before dying on Ctrl+C delivered while the app
  /// is in cooked mode (during raw-mode menus Ctrl+C arrives as a byte and
  /// is handled by the UI instead), on SIGTERM, and on SIGHUP.
  ///
  /// [deferSignalExit] holds off SIGINT and SIGTERM while a caller finishes
  /// its own cleanup. A hangup never waits: the terminal is already gone.
  /// Returns true if the caller installed the watch and owns its cleanup.
  bool installSignalRestore() {
    if (_signalSubs.isNotEmpty) {
      return false;
    }
    _watchSignal(ProcessSignal.sigint, 130, deferrable: true);
    if (!Platform.isWindows) {
      _watchSignal(ProcessSignal.sigterm, 143, deferrable: true);
    }
    _watchSignal(ProcessSignal.sighup, 129, deferrable: false);
    return true;
  }

  void _watchSignal(
    ProcessSignal signal,
    int exitCode, {
    required bool deferrable,
  }) {
    _signalSubs.add(
      signal.watch().listen(
        (ProcessSignal _) {
          if (deferrable && _signalExitDeferrals > 0) return;
          runSignalExitHooks();
          try {
            restoreTerminal();
            stdout.writeln();
          } catch (_) {
            // A hung-up terminal can refuse the restore; exit regardless.
          }
          exit(exitCode);
        },
        // Platforms without this signal report it here rather than on watch.
        onError: (Object _) {},
      ),
    );
  }

  int get terminalColumns => stdout.hasTerminal ? stdout.terminalColumns : 100;

  int get terminalLines => stdout.hasTerminal ? stdout.terminalLines : 24;
}

/// A 1-based cursor position as reported by the terminal.
class TermCursor {
  const TermCursor(this.row, this.col);

  final int row;
  final int col;
}

class TermInputUnavailable implements Exception {
  const TermInputUnavailable();

  @override
  String toString() => 'Terminal input is no longer readable';
}

/// Messages from the [TermIo.startInputPump] helper besides input bytes.
const int _pumpIdle = -1;
const int _pumpFailedSignal = -2;

/// The main-isolate end of one [TermIo.startInputPump] reader.
final class _InputPump {
  final ReceivePort inbox = ReceivePort();
  final Completer<SendPort> control = Completer<SendPort>();
  final Completer<void> exited = Completer<void>();
  Isolate? isolate;
  bool stopping = false;
}

/// The helper isolate behind [TermIo.startInputPump]: forwards each stdin
/// byte, and [_pumpIdle] for each raw-mode silence tick, until any message
/// arrives on the port it hands back.
Future<void> _pumpStdin(SendPort out) async {
  final ReceivePort control = ReceivePort();
  bool running = true;
  control.listen((Object? _) => running = false);
  out.send(control.sendPort);
  final Stopwatch read = Stopwatch()..start();
  while (running) {
    read.reset();
    final int byte;
    try {
      byte = stdin.readByteSync();
    } on StdinException {
      out.send(_pumpFailedSignal);
      break;
    } on OSError {
      out.send(_pumpFailedSignal);
      break;
    }
    out.send(byte < 0 ? _pumpIdle : byte);
    // Each pass yields so a stop request is seen within one read. A read
    // that came back empty at once (a hung-up terminal) must not spin.
    await Future<void>.delayed(
      byte < 0 && read.elapsedMilliseconds < TermIo._instantRead.inMilliseconds
          ? TermIo._instantRead
          : Duration.zero,
    );
  }
  control.close();
}
