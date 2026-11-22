import 'dart:async';
import 'dart:io';

import 'pterodactyl_console_protocol.dart';
import 'pterodactyl_console_replay.dart';
import 'pterodactyl_errors.dart';
import 'pterodactyl_models.dart';
import 'pterodactyl_profile.dart';

typedef PterodactylConsoleCredentialLoader =
    Future<PterodactylWebsocketCredentials> Function(String identifier);

abstract interface class PterodactylConsoleSocket {
  Stream<Object?> get messages;
  int? get closeCode;
  String? get closeReason;

  Future<void> sendText(String text);
  Future<void> close([int? code, String? reason]);
}

abstract interface class PterodactylConsoleSocketConnector {
  Future<PterodactylConsoleSocket> connect(
    Uri socketUri, {
    required String origin,
  });
}

final class DartIoPterodactylConsoleSocketConnector
    implements PterodactylConsoleSocketConnector {
  const DartIoPterodactylConsoleSocketConnector({
    this.pingInterval = const Duration(seconds: 20),
    this.connectTimeout = const Duration(seconds: 15),
    this.trustedCertificatePath,
  });

  final Duration pingInterval;
  final Duration connectTimeout;

  /// The profile's private CA; Wings nodes are usually signed by it too.
  final String? trustedCertificatePath;

  @override
  Future<PterodactylConsoleSocket> connect(
    Uri socketUri, {
    required String origin,
  }) async {
    _requireSecureSocketUri(socketUri);
    _requirePanelOrigin(origin);
    final String? certificate = trustedCertificatePath;
    // Owned even without a CA so a timeout can force-close the pending
    // upgrade instead of leaving it to the shared default client.
    final HttpClient client = certificate == null
        ? HttpClient()
        : HttpClient(
            context: SecurityContext(withTrustedRoots: true)
              ..setTrustedCertificates(certificate),
          );
    final Future<WebSocket> pending = WebSocket.connect(
      socketUri.toString(),
      headers: <String, String>{'Origin': origin},
      compression: CompressionOptions.compressionOff,
      customClient: client,
    );
    try {
      final WebSocket socket = await pending.timeout(connectTimeout);
      socket.pingInterval = pingInterval;
      // The upgraded socket is detached from the client, so closing it here
      // only releases the client's idle state.
      client.close();
      return _DartIoPterodactylConsoleSocket(socket);
    } on TimeoutException {
      client.close(force: true);
      // A socket that still wins the race has no owner left to close it.
      unawaited(
        pending.then<void>(
          (WebSocket orphan) =>
              orphan.close(WebSocketStatus.goingAway, 'Connect timed out'),
          onError: (Object _) {},
        ),
      );
      rethrow;
    } catch (_) {
      client.close(force: true);
      rethrow;
    }
  }

  static void _requirePanelOrigin(String origin) {
    final Uri? uri = Uri.tryParse(origin);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.origin != origin) {
      throw const FormatException('Invalid Pterodactyl WebSocket Origin.');
    }
  }
}

final class _DartIoPterodactylConsoleSocket
    implements PterodactylConsoleSocket {
  const _DartIoPterodactylConsoleSocket(this._socket);

  final WebSocket _socket;

  @override
  Stream<Object?> get messages => _socket;

  @override
  int? get closeCode => _socket.closeCode;

  @override
  String? get closeReason => _socket.closeReason;

  @override
  Future<void> sendText(String text) async {
    _socket.add(text);
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    await _socket.close(code, reason);
  }
}

/// Shared engine boundary used by both interactive and future headless console
/// frontends. It owns authentication, token refresh, and socket lifecycle.
abstract interface class PterodactylConsoleConnection {
  Stream<PterodactylConsoleEvent> get events;
  Future<void> get done;

  Future<void> connect();
  Future<void> requestLogs();
  Future<void> requestStats();
  Future<void> sendCommand(String command);
  Future<void> close();
}

final class PterodactylConsoleSession implements PterodactylConsoleConnection {
  PterodactylConsoleSession({
    required this.profile,
    required String serverIdentifier,
    required PterodactylConsoleCredentialLoader loadCredentials,
    PterodactylConsoleSocketConnector connector =
        const DartIoPterodactylConsoleSocketConnector(),
    Duration reconnectInitialDelay = const Duration(milliseconds: 250),
    Duration reconnectMaximumDelay = const Duration(seconds: 5),
    Duration authenticationTimeout = const Duration(seconds: 15),
  }) : serverIdentifier = _validateIdentifier(serverIdentifier),
       _loadCredentials = loadCredentials,
       _connector = connector,
       _authenticationTimeout = authenticationTimeout,
       _reconnectInitialDelay = _validateReconnectDelay(
         reconnectInitialDelay,
         'reconnectInitialDelay',
       ),
       _reconnectMaximumDelay = _validateReconnectDelay(
         reconnectMaximumDelay,
         'reconnectMaximumDelay',
       ) {
    if (_reconnectMaximumDelay < _reconnectInitialDelay) {
      throw ArgumentError.value(
        reconnectMaximumDelay,
        'reconnectMaximumDelay',
        'must be at least reconnectInitialDelay',
      );
    }
  }

  final PterodactylProfile profile;
  final String serverIdentifier;
  final PterodactylConsoleCredentialLoader _loadCredentials;
  final PterodactylConsoleSocketConnector _connector;
  final Duration _reconnectInitialDelay;
  final Duration _reconnectMaximumDelay;
  final Duration _authenticationTimeout;

  /// How long lines of a reconnect replay may be held back before they are
  /// shown anyway.
  static const Duration _replayWindow = Duration(seconds: 3);
  final PterodactylConsoleReplayFilter _replay =
      PterodactylConsoleReplayFilter();
  Timer? _replayTimer;
  final StreamController<PterodactylConsoleEvent> _events =
      StreamController<PterodactylConsoleEvent>.broadcast(sync: true);
  final Completer<void> _done = Completer<void>();

  PterodactylConsoleSocket? _socket;
  Uri? _socketUri;
  Future<void>? _refreshing;
  Future<void>? _reconnecting;
  Timer? _reconnectTimer;
  Completer<void>? _reconnectDelay;
  Completer<void>? _authentication;
  int _generation = 0;
  bool _started = false;
  bool _closed = false;
  bool _hasConnected = false;
  bool _authenticated = false;

  /// Host of the node socket being opened, for failure messages.
  String? _nodeHost;

  /// Wings replays its recent log on `send logs`. Only a new socket needs
  /// that replay; a token refresh keeps the socket and its scrollback.
  bool _historyPending = true;

  @override
  Stream<PterodactylConsoleEvent> get events => _events.stream;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> connect() async {
    if (_started) throw StateError('The console session has already started.');
    if (_closed) throw StateError('The console session is closed.');
    _started = true;
    _emit(
      const PterodactylConsoleConnectionEvent(
        PterodactylConsoleConnectionState.connecting,
      ),
    );
    try {
      final PterodactylWebsocketCredentials credentials =
          await _loadCredentials(serverIdentifier);
      await _open(credentials);
      await _waitForAuthentication();
    } catch (error) {
      final String reason = _failureReason(error);
      await _end(reason);
      throw PterodactylConsoleUnavailableException(reason);
    }
  }

  @override
  Future<void> requestLogs() => _send(
    PterodactylConsoleFrames.requestLogs(),
    requireAuthenticated: true,
    recoverTransportFailure: true,
  );

  @override
  Future<void> requestStats() => _send(
    PterodactylConsoleFrames.requestStats(),
    requireAuthenticated: true,
    recoverTransportFailure: true,
  );

  @override
  Future<void> sendCommand(String command) => _send(
    PterodactylConsoleFrames.sendCommand(command),
    requireAuthenticated: true,
    recoverTransportFailure: true,
  );

  Future<void> _open(PterodactylWebsocketCredentials credentials) async {
    _requireSecureSocketUri(credentials.socketUri);
    _nodeHost = credentials.socketUri.host;
    final PterodactylConsoleSocket next = await _connector.connect(
      credentials.socketUri,
      origin: profile.origin,
    );
    if (_closed) {
      await next.close(WebSocketStatus.normalClosure, 'Session closed');
      return;
    }

    final int generation = ++_generation;
    _authenticated = false;
    _authentication = Completer<void>();
    _socket = next;
    _socketUri = credentials.socketUri;
    next.messages.listen(
      (Object? message) => _handleMessage(generation, message),
      onError: (Object _) => _handleSocketError(generation, next),
      onDone: () => _handleSocketDone(generation, next),
      cancelOnError: false,
    );
    try {
      await _send(PterodactylConsoleFrames.authenticate(credentials.token));
    } catch (_) {
      if (generation == _generation) {
        _generation++;
        _socket = null;
      }
      unawaited(
        _closeSocket(next, WebSocketStatus.goingAway, 'Authentication failed'),
      );
      // The send failure itself is propagated to the caller. Clearing this
      // completer avoids creating a second, unobserved asynchronous error
      // before connect() has begun waiting for the authentication response.
      _authentication = null;
      rethrow;
    }
  }

  void _handleMessage(int generation, Object? message) {
    if (_closed || generation != _generation) return;
    if (message is! String) {
      _emit(
        const PterodactylConsoleProtocolWarning(
          'Ignored a non-text console event.',
        ),
      );
      return;
    }
    final PterodactylConsoleEvent event = PterodactylConsoleEventParser.parse(
      message,
    );
    if (event case PterodactylConsoleOutput(:final List<String> lines)) {
      final List<String> shown = _replay.accept(lines);
      if (shown.isNotEmpty) _emit(PterodactylConsoleOutput(shown));
      return;
    }
    _emit(event);
    switch (event) {
      case PterodactylConsoleAuthenticated():
        final bool reconnected = _hasConnected;
        _hasConnected = true;
        _authenticated = true;
        final Completer<void>? authentication = _authentication;
        if (authentication != null && !authentication.isCompleted) {
          authentication.complete();
          _emit(
            const PterodactylConsoleConnectionEvent(
              PterodactylConsoleConnectionState.connected,
            ),
          );
        }
        final bool history = _historyPending;
        _historyPending = false;
        if (history && reconnected) _beginReplay();
        unawaited(_requestInitialData(history: history));
      case PterodactylConsoleTokenExpiring():
        _refreshAuthentication();
      case PterodactylConsoleTokenExpired():
        _refreshAuthentication();
      case PterodactylConsoleDaemonMessage(
        isError: true,
        :final String message,
      ):
        // Wings answers a bad token with `jwt error` and never sends auth
        // success, so waiting for the timeout only delays the same failure.
        final Completer<void>? authentication = _authentication;
        if (!_authenticated &&
            authentication != null &&
            !authentication.isCompleted) {
          authentication.completeError(_ConsoleAuthenticationRejected(message));
        }
      default:
        break;
    }
  }

  /// The log replay that follows repeats lines shown before the drop.
  void _beginReplay() {
    _flushReplay();
    _replay.beginReplay();
    _replayTimer = Timer(_replayWindow, _flushReplay);
  }

  void _flushReplay() {
    _replayTimer?.cancel();
    _replayTimer = null;
    final List<String> released = _replay.flush();
    if (released.isNotEmpty) _emit(PterodactylConsoleOutput(released));
  }

  Future<void> _requestInitialData({required bool history}) async {
    try {
      if (history) await requestLogs();
      await requestStats();
    } catch (_) {
      _emit(
        const PterodactylConsoleProtocolWarning(
          'Unable to request remote console history and statistics.',
        ),
      );
    }
  }

  void _refreshAuthentication() {
    // A reconnect already fetched a fresh one-use token. Ignore lifecycle
    // notifications delivered during that authentication handshake so token
    // refresh and transport recovery can never install competing sockets.
    if (_reconnecting != null) return;
    final Future<void>? current = _refreshing;
    if (current != null) {
      return;
    }
    _emit(
      const PterodactylConsoleConnectionEvent(
        PterodactylConsoleConnectionState.refreshing,
      ),
    );
    _authenticated = false;
    final Future<void> operation = _performRefresh();
    _refreshing = operation;
    unawaited(
      operation
          .catchError((Object error) async {
            final String? fatal = _fatalApiReason(error);
            if (fatal != null) {
              await _end(fatal);
              return;
            }
            _emit(
              const PterodactylConsoleConnectionEvent(
                PterodactylConsoleConnectionState.error,
                message: 'Unable to refresh remote console authentication.',
              ),
            );
            if (_closed || !_hasConnected) {
              await close();
              return;
            }
            _retireActiveSocket('Authentication refresh failed');
            _startReconnect();
          })
          .whenComplete(() {
            if (identical(_refreshing, operation)) _refreshing = null;
            if (!_closed && _hasConnected && _socket == null) {
              _startReconnect();
            }
          }),
    );
  }

  Future<void> _performRefresh() async {
    final PterodactylWebsocketCredentials credentials = await _loadCredentials(
      serverIdentifier,
    );
    final PterodactylConsoleSocket? previous = _socket;
    if (credentials.socketUri == _socketUri) {
      final Completer<void> authentication = Completer<void>();
      _authentication = authentication;
      try {
        await _send(PterodactylConsoleFrames.authenticate(credentials.token));
      } catch (_) {
        // Nobody awaits this completer yet; a later close() would otherwise
        // fail it as an unhandled asynchronous error.
        if (identical(_authentication, authentication)) {
          _authentication = null;
        }
        rethrow;
      }
      await _waitForAuthentication();
    } else {
      try {
        await _open(credentials);
        await _waitForAuthentication();
      } finally {
        // _open() installs the replacement as the active generation. The
        // previous listener and socket must therefore be retired whether the
        // replacement authenticates or fails; otherwise they are unreachable
        // from close() and remain alive until the peer happens to disconnect.
        if (previous != null) {
          unawaited(
            _closeSocket(
              previous,
              WebSocketStatus.goingAway,
              'Endpoint refreshed',
            ),
          );
        }
      }
    }
  }

  Future<void> _waitForAuthentication() async {
    final Completer<void>? authentication = _authentication;
    if (authentication == null) {
      throw StateError('Remote console authentication was not started.');
    }
    try {
      await authentication.future.timeout(_authenticationTimeout);
    } finally {
      if (identical(_authentication, authentication)) {
        _authentication = null;
      }
    }
  }

  void _handleSocketError(int generation, PterodactylConsoleSocket socket) {
    if (_closed || generation != _generation) return;
    _handleSocketLoss(
      generation,
      socket,
      message: 'The remote console socket reported an error.',
      closeSocket: true,
    );
  }

  void _handleSocketDone(int generation, PterodactylConsoleSocket socket) {
    if (_closed || generation != _generation) return;
    final String? reason = socket.closeReason;
    _handleSocketLoss(
      generation,
      socket,
      message: reason == null || reason.isEmpty
          ? 'Remote console disconnected.'
          : PterodactylConsoleSanitizer.text(reason),
      closeSocket: false,
    );
  }

  void _handleSocketLoss(
    int generation,
    PterodactylConsoleSocket socket, {
    required String message,
    required bool closeSocket,
  }) {
    if (_closed || generation != _generation) return;
    _generation++;
    _socket = null;
    _authenticated = false;
    _emit(
      PterodactylConsoleConnectionEvent(
        PterodactylConsoleConnectionState.disconnected,
        message: message,
      ),
    );
    _failAuthentication();
    if (closeSocket) {
      unawaited(
        _closeSocket(socket, WebSocketStatus.goingAway, 'Transport error'),
      );
    }
    // Before the first auth success, connect() owns the failure: it reports
    // the reason and closes the session.
    if (_hasConnected && _refreshing == null) {
      _startReconnect();
    }
  }

  void _startReconnect() {
    if (_closed || !_hasConnected || _reconnecting != null) return;
    final Future<void> operation = _reconnect();
    _reconnecting = operation;
    unawaited(_completeReconnect(operation));
  }

  Future<void> _completeReconnect(Future<void> operation) async {
    try {
      await operation;
    } finally {
      if (identical(_reconnecting, operation)) {
        _reconnecting = null;
      }
      // A replacement can authenticate and close again before its reconnect
      // operation has unwound. Re-check after releasing the single-flight
      // guard so that narrow race cannot leave a dead console session behind.
      if (!_closed && _hasConnected && _socket == null) {
        _startReconnect();
      }
    }
  }

  Future<void> _reconnect() async {
    Duration delay = _reconnectInitialDelay;
    bool busyReported = false;
    _historyPending = true;
    while (!_closed && _socket == null) {
      _emit(
        const PterodactylConsoleConnectionEvent(
          PterodactylConsoleConnectionState.reconnecting,
          message: 'Reconnecting remote console.',
        ),
      );
      if (!await _waitForReconnectDelay(delay) || _socket != null) return;
      try {
        final PterodactylWebsocketCredentials credentials =
            await _loadCredentials(serverIdentifier);
        if (_closed || _socket != null) return;
        await _open(credentials);
        await _waitForAuthentication();
        return;
      } catch (error) {
        if (_closed) return;
        final String? fatal =
            _fatalApiReason(error) ??
            (error is _ConsoleAuthenticationRejected
                ? _failureReason(error)
                : null);
        if (fatal != null) {
          await _end(fatal);
          return;
        }
        if (_serverBusy(error) && !busyReported) {
          busyReported = true;
          _emit(
            const PterodactylConsoleConnectionEvent(
              PterodactylConsoleConnectionState.disconnected,
              message:
                  'The server is installing, restoring, or transferring; the '
                  'console reconnects when it is ready.',
            ),
          );
        }
        _retireActiveSocket('Reconnect attempt failed');
        delay = _nextReconnectDelay(delay);
      }
    }
  }

  Future<bool> _waitForReconnectDelay(Duration delay) async {
    if (_closed) return false;
    final Completer<void> wakeup = Completer<void>();
    _reconnectDelay = wakeup;
    _reconnectTimer = Timer(delay, wakeup.complete);
    await wakeup.future;
    if (identical(_reconnectDelay, wakeup)) {
      _reconnectDelay = null;
      _reconnectTimer = null;
    }
    return !_closed;
  }

  void _cancelReconnectDelay() {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    final Completer<void>? wakeup = _reconnectDelay;
    _reconnectDelay = null;
    if (wakeup != null && !wakeup.isCompleted) wakeup.complete();
  }

  Duration _nextReconnectDelay(Duration current) {
    final int currentMilliseconds = current.inMilliseconds;
    final int maximumMilliseconds = _reconnectMaximumDelay.inMilliseconds;
    if (currentMilliseconds >= maximumMilliseconds) {
      return _reconnectMaximumDelay;
    }
    final int doubled = currentMilliseconds * 2;
    return Duration(
      milliseconds: doubled > maximumMilliseconds
          ? maximumMilliseconds
          : doubled,
    );
  }

  void _retireActiveSocket(String reason) {
    final PterodactylConsoleSocket? socket = _socket;
    if (socket == null) return;
    _generation++;
    _socket = null;
    _authenticated = false;
    _failAuthentication();
    unawaited(_closeSocket(socket, WebSocketStatus.goingAway, reason));
  }

  Future<void> _closeSocket(
    PterodactylConsoleSocket socket,
    int code,
    String reason,
  ) async {
    try {
      await socket.close(code, reason);
    } catch (_) {
      // The socket is already unusable. Generation checks keep any late
      // callbacks inert, so cleanup failure must not stop reconnect/teardown.
    }
  }

  Future<void> _send(
    String frame, {
    bool requireAuthenticated = false,
    bool recoverTransportFailure = false,
  }) async {
    if (_closed) throw StateError('The console session is closed.');
    final PterodactylConsoleSocket? socket = _socket;
    if (socket == null || (requireAuthenticated && !_authenticated)) {
      throw StateError('The console session is not connected.');
    }
    final int generation = _generation;
    try {
      await socket.sendText(frame);
    } catch (_) {
      if (recoverTransportFailure &&
          !_closed &&
          generation == _generation &&
          identical(socket, _socket)) {
        _handleSocketLoss(
          generation,
          socket,
          message: 'The remote console transport rejected an outbound frame.',
          closeSocket: true,
        );
      }
      rethrow;
    }
  }

  /// Stops a session that retrying cannot repair, telling the frontend why.
  Future<void> _end(String reason) async {
    if (_closed) return;
    _emit(
      PterodactylConsoleConnectionEvent(
        PterodactylConsoleConnectionState.ended,
        message: reason,
      ),
    );
    await close();
  }

  /// Client errors mean the key, permission, or server is gone; repeating the
  /// same request cannot succeed. Timeouts, rate limits, and a busy server
  /// are transient.
  static String? _fatalApiReason(Object error) => switch (error) {
    PterodactylApiException(:final int statusCode, :final String message)
        when statusCode >= 400 &&
            statusCode < 500 &&
            statusCode != HttpStatus.requestTimeout &&
            statusCode != HttpStatus.tooManyRequests &&
            !_serverBusy(error) =>
      message,
    _ => null,
  };

  /// The panel answers 409 while the server installs, restores a backup, or
  /// moves to another node.
  static bool _serverBusy(Object error) =>
      error is PterodactylApiException &&
      error.statusCode == HttpStatus.conflict;

  String _failureReason(Object error) => switch (error) {
    PterodactylException(:final String message) => message,
    _ConsoleAuthenticationRejected(:final String message) =>
      message.isEmpty
          ? 'The remote console refused authentication.'
          : 'The remote console refused authentication ($message).',
    StateError() when !_hasConnected =>
      'The remote console closed before it finished connecting.',
    TimeoutException() =>
      'The remote console did not authenticate within '
          '${_authenticationTimeout.inSeconds} seconds.',
    final TlsException tls when pterodactylCertificateRejected(tls) =>
      'The server node\'s TLS certificate is not trusted, so the remote '
          'console cannot connect.',
    final TlsException tls =>
      'TLS handshake with ${_nodeHost ?? 'the server node'} failed: '
          '${pterodactylTlsReason(tls)}; check that the node serves HTTPS on '
          'that port.',
    FormatException(:final String message) => message,
    _ => 'Unable to reach the server node for the remote console.',
  };

  void _emit(PterodactylConsoleEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _cancelReconnectDelay();
    _replayTimer?.cancel();
    _replayTimer = null;
    _failAuthentication();
    _generation++;
    _authenticated = false;
    final PterodactylConsoleSocket? socket = _socket;
    _socket = null;
    try {
      // WebSocket.close owns its underlying receive subscription. Cancelling
      // the public stream listener first also cancels dart:io's native socket
      // read, then close() races a second shutdown against that closed secure
      // socket (observed as `_RawSecureSocket.read: Reading from a closed
      // socket`). Let the WebSocket perform the close handshake and finish its
      // receive side itself; [_closed]/generation already make late callbacks
      // inert.
      await socket?.close(WebSocketStatus.normalClosure, 'Detached');
    } finally {
      _finish();
    }
  }

  void _failAuthentication() {
    final Completer<void>? authentication = _authentication;
    if (authentication != null && !authentication.isCompleted) {
      authentication.completeError(
        StateError('Remote console authentication did not complete.'),
      );
    }
  }

  void _finish() {
    if (!_done.isCompleted) _done.complete();
    if (!_events.isClosed) unawaited(_events.close());
  }

  static String _validateIdentifier(String value) {
    final String result = value.trim();
    if (result.isEmpty ||
        result.length > 128 ||
        RegExp(r'[\x00-\x20\x7f]').hasMatch(result)) {
      throw const FormatException('Invalid Pterodactyl server identifier.');
    }
    return result;
  }

  static Duration _validateReconnectDelay(Duration value, String name) {
    if (value <= Duration.zero) {
      throw ArgumentError.value(value, name, 'must be greater than zero');
    }
    return value;
  }
}

/// A `jwt error` or `daemon error` frame received in place of auth success.
final class _ConsoleAuthenticationRejected implements Exception {
  const _ConsoleAuthenticationRejected(this.message);

  final String message;
}

void _requireSecureSocketUri(Uri socketUri) {
  if (socketUri.scheme != 'wss' ||
      socketUri.host.isEmpty ||
      socketUri.userInfo.isNotEmpty ||
      socketUri.hasQuery ||
      socketUri.hasFragment ||
      (socketUri.hasPort && (socketUri.port < 1 || socketUri.port > 65535))) {
    throw const FormatException(
      'Pterodactyl console sockets must use a clean wss URL.',
    );
  }
}
