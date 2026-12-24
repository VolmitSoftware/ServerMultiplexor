import 'dart:async';

import '../monitor/console_log.dart';
import '../monitor/console_view.dart';
import '../monitor/server_console.dart';
import 'pterodactyl_console_protocol.dart';
import 'pterodactyl_console_session.dart';

/// A remote server's live console in the dashboard. The socket opens once the
/// server stayed selected for a moment and closes when another one is.
final class PterodactylDashboardConsole implements ServerConsole {
  PterodactylDashboardConsole(
    this._open, {
    this.settleTime = const Duration(milliseconds: 500),
  });

  final Future<PterodactylConsoleConnection> Function() _open;
  final Duration settleTime;

  @override
  ConsoleView view = ConsoleView(console: ConsoleLog.live());

  @override
  String? get message => _message;
  String? _message = _connecting;
  static const String _connecting = 'Connecting';

  final Stopwatch _shown = Stopwatch();
  PterodactylConsoleConnection? _connection;
  StreamSubscription<PterodactylConsoleEvent>? _events;

  /// Counts openings, so one that finishes after [rest] is dropped.
  int _opening = 0;
  bool _busy = false;
  bool _ended = false;
  bool _changed = false;

  @override
  Future<bool> poll() async {
    if (!_shown.isRunning) _shown.start();
    if (_connection == null &&
        !_busy &&
        !_ended &&
        _shown.elapsed >= settleTime) {
      unawaited(_connect());
    }
    final bool changed = _changed;
    _changed = false;
    return changed;
  }

  Future<void> _connect() async {
    _busy = true;
    final int opening = ++_opening;
    PterodactylConsoleConnection? connection;
    try {
      connection = await _open();
      if (opening != _opening) {
        await connection.close();
        return;
      }
      // The panel sends its recent lines again on every new connection.
      view = ConsoleView(console: ConsoleLog.live());
      _connection = connection;
      _events = connection.events.listen(_receive);
      await connection.connect();
    } on Object catch (error) {
      if (opening != _opening) return;
      _say('$error', ended: true);
      unawaited(connection?.close().catchError((Object _) {}));
    } finally {
      if (opening == _opening) _busy = false;
    }
  }

  void _receive(PterodactylConsoleEvent event) {
    switch (event) {
      case PterodactylConsoleOutput(:final List<String> lines):
        view.console.append(lines);
        _changed = true;
      case PterodactylConsoleInstallOutput(:final List<String> lines):
        view.console.append(lines);
        _changed = true;
      case PterodactylConsoleDaemonMessage(
        :final String message,
        :final bool isError,
      ):
        view.console.append(<String>[
          if (isError) '[ERROR] $message' else message,
        ]);
        _changed = true;
      case PterodactylConsoleConnectionEvent(
        :final PterodactylConsoleConnectionState state,
        :final String? message,
      ):
        switch (state) {
          case PterodactylConsoleConnectionState.connected:
            _say(null);
          case PterodactylConsoleConnectionState.ended:
            _say(message ?? 'Disconnected', ended: true);
          case PterodactylConsoleConnectionState.reconnecting:
            _say('Reconnecting');
          default:
            break;
        }
      default:
        break;
    }
  }

  void _say(String? message, {bool ended = false}) {
    _message = message;
    _ended = ended;
    _changed = true;
  }

  /// Shows a [command] that was sent, which the panel does not repeat.
  void echo(String command) {
    view.console.append(<String>['> $command']);
    _changed = true;
  }

  @override
  void rest() {
    _opening++;
    _busy = false;
    _ended = false;
    _message = _connecting;
    _shown
      ..stop()
      ..reset();
    final PterodactylConsoleConnection? connection = _connection;
    final StreamSubscription<PterodactylConsoleEvent>? events = _events;
    _connection = null;
    _events = null;
    unawaited(events?.cancel().catchError((Object _) {}));
    unawaited(connection?.close().catchError((Object _) {}));
  }
}
