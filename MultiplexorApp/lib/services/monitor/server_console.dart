/// Where the console lines of a server come from, and which consoles stay
/// open while the dashboard moves between servers.
library;

import 'dart:async';
import 'dart:collection';

import '../../utils/terminal/theme.dart';
import '../minecraft_console_completion.dart';
import 'console_log.dart';
import 'console_view.dart';
import 'log_source.dart';

abstract interface class ServerConsole {
  ConsoleView get view;

  /// Shown while there are no lines, such as a connection being made.
  String? get message;

  /// Reads new output. Returns whether there is something new to draw.
  Future<bool> poll();

  /// The server is no longer on screen.
  void rest();
}

/// The capture of a server's terminal and its own log file.
final class LogConsole implements ServerConsole {
  LogConsole({
    required LogSource console,
    LogSource? log,
    ColorDepth depth = ColorDepth.truecolor,
  }) : view = ConsoleView(
         console: ConsoleLog(console, depth: depth),
         log: log == null ? null : ConsoleLog(log, depth: depth),
       );

  @override
  final ConsoleView view;

  @override
  String? get message => null;

  @override
  Future<bool> poll() async {
    final ConsoleLog source = view.source;
    bool changed = await source.poll();
    if (view.wantsOlder) {
      final bool searching = view.searching;
      if (await source.loadOlder()) changed = true;
      view.resumeSearch();
      if (view.searching != searching) changed = true;
    }
    return changed;
  }

  @override
  void rest() {}
}

/// Keeps the last few consoles, so coming back to a server finds the same
/// lines, position and search.
final class MonitorConsoles {
  MonitorConsoles(this._open);

  final ServerConsole? Function(String instance) _open;

  static const int kept = 8;
  static const Duration interval = Duration(milliseconds: 250);

  final LinkedHashMap<String, ServerConsole> _consoles =
      LinkedHashMap<String, ServerConsole>();
  final Map<String, _Learned> _learned = <String, _Learned>{};
  String? _shown;
  final Set<ServerConsole> _reading = Set<ServerConsole>.identity();
  final Stopwatch _since = Stopwatch();

  /// The console of [instance], which is now the one on screen.
  ServerConsole? show(String? instance) {
    if (instance != _shown) {
      _consoles[_shown]?.rest();
      _shown = instance;
      _since
        ..stop()
        ..reset();
    }
    if (instance == null) return null;
    final ServerConsole? console =
        _consoles.remove(instance) ?? _open(instance);
    if (console == null) return null;
    _consoles[instance] = console;
    if (_consoles.length > kept) {
      _consoles.remove(_consoles.keys.first)?.rest();
    }
    return console;
  }

  /// Command and player names seen in the output of [instance].
  MinecraftConsoleCompletion? completion(String? instance) =>
      instance == null ? null : _learn(instance).completion;

  _Learned _learn(String instance) {
    final _Learned learned = _learned.putIfAbsent(instance, _Learned.new);
    final ConsoleLog? log = _consoles[instance]?.view.console;
    if (log == null || log.lines.isEmpty) return learned;
    if (log.generation != learned.generation) {
      learned
        ..generation = log.generation
        ..last = log.lines.last.id - 2000;
    }
    for (final ConsoleLine line
        in log.lines.reversed
            .takeWhile((ConsoleLine line) => line.id > learned.last)
            .toList()
            .reversed) {
      learned.completion.observeOutputLine(line.plain);
    }
    learned.last = log.lines.last.id;
    return learned;
  }

  /// Reads the console on screen when it is time to, off the render path.
  /// [changed] runs once there is something new to draw.
  void poll(void Function() changed) {
    final String? instance = _shown;
    final ServerConsole? console = _consoles[instance];
    if (console == null || _reading.contains(console)) return;
    if (_since.isRunning &&
        _since.elapsed < interval &&
        !console.view.wantsOlder) {
      return;
    }
    _reading.add(console);
    _since
      ..reset()
      ..start();
    unawaited(_read(instance!, console, changed));
  }

  Future<void> _read(
    String instance,
    ServerConsole console,
    void Function() changed,
  ) async {
    bool drew = false;
    try {
      drew = await console.poll();
    } finally {
      _reading.remove(console);
    }
    if (drew && instance == _shown) changed();
  }

  /// Drops the consoles of servers that are gone.
  void retain(Iterable<String> instances) {
    final Set<String> known = instances.toSet();
    for (final String id in _consoles.keys.toList()) {
      if (!known.contains(id)) _consoles.remove(id)?.rest();
    }
    _learned.removeWhere((String id, _Learned _) => !known.contains(id));
  }

  /// Rests every console; the lines stay for the next [show].
  void rest() {
    for (final ServerConsole console in _consoles.values) {
      console.rest();
    }
    _shown = null;
  }
}

final class _Learned {
  final MinecraftConsoleCompletion completion = MinecraftConsoleCompletion();
  int generation = -1;

  /// The newest line already read.
  int last = 0;
}
