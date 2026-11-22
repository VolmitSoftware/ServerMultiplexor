import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/pterodactyl/pterodactyl_console_protocol.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_console_session.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_errors.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_models.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_profile.dart';
import 'package:test/test.dart';

import '../../support/test_certificates.dart';

void main() {
  group('node certificates', () {
    late final TestCertificates certificates;
    late final HttpServer server;

    setUpAll(() async {
      certificates = await TestCertificates.create();
      server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain(certificates.leafCertificate)
          ..usePrivateKey(certificates.leafKey),
      );
      server.listen((HttpRequest request) async {
        final WebSocket socket = await WebSocketTransformer.upgrade(request);
        await socket.close();
      });
    });
    tearDownAll(() async {
      await server.close(force: true);
      certificates.delete();
    });

    Uri socketUri() => Uri.parse('wss://127.0.0.1:${server.port}/ws');

    test('trusts the profile CA for the node socket', () async {
      final PterodactylConsoleSocket socket =
          await DartIoPterodactylConsoleSocketConnector(
            trustedCertificatePath: certificates.authorityCertificate,
          ).connect(socketUri(), origin: _profile.origin);
      await socket.close();
    });

    test('rejects a node certificate without that CA', () async {
      await expectLater(
        const DartIoPterodactylConsoleSocketConnector().connect(
          socketUri(),
          origin: _profile.origin,
        ),
        throwsA(isA<TlsException>()),
      );
    });

    test('an untrusted node certificate is named as such', () async {
      final PterodactylConsoleSession session = PterodactylConsoleSession(
        profile: _profile,
        serverIdentifier: 'abc123',
        loadCredentials: (String _) async =>
            _credentialsAt('token', '127.0.0.1:${server.port}'),
      );

      await expectLater(
        session.connect(),
        throwsA(
          isA<PterodactylConsoleUnavailableException>().having(
            (PterodactylConsoleUnavailableException error) => error.message,
            'message',
            contains('not trusted'),
          ),
        ),
      );
    });

    test('a handshake cut short is not called a certificate problem', () async {
      final HttpServer plain = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      plain.listen((HttpRequest request) => request.response.close());
      addTearDown(() => plain.close(force: true));
      final PterodactylConsoleSession session = PterodactylConsoleSession(
        profile: _profile,
        serverIdentifier: 'abc123',
        loadCredentials: (String _) async =>
            _credentialsAt('token', '127.0.0.1:${plain.port}'),
      );

      await expectLater(
        session.connect(),
        throwsA(
          isA<PterodactylConsoleUnavailableException>().having(
            (PterodactylConsoleUnavailableException error) => error.message,
            'message',
            allOf(
              contains('TLS handshake with 127.0.0.1 failed'),
              contains('HTTPS'),
              isNot(contains('not trusted')),
            ),
          ),
        ),
      );
    });

    test('a node that never answers the upgrade is disconnected', () async {
      // TLS completes, then the node stays silent instead of answering the
      // WebSocket upgrade.
      final SecureServerSocket silent = await SecureServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain(certificates.leafCertificate)
          ..usePrivateKey(certificates.leafKey),
      );
      final List<SecureSocket> accepted = <SecureSocket>[];
      final Completer<void> peerClosed = Completer<void>();
      silent.listen((SecureSocket socket) {
        accepted.add(socket);
        socket.listen(
          (List<int> _) {},
          onDone: () {
            if (!peerClosed.isCompleted) peerClosed.complete();
          },
          onError: (Object _) {
            if (!peerClosed.isCompleted) peerClosed.complete();
          },
        );
      });
      addTearDown(() async {
        for (final SecureSocket socket in accepted) {
          socket.destroy();
        }
        await silent.close();
      });

      await expectLater(
        DartIoPterodactylConsoleSocketConnector(
          connectTimeout: const Duration(milliseconds: 300),
          trustedCertificatePath: certificates.authorityCertificate,
        ).connect(
          Uri.parse('wss://127.0.0.1:${silent.port}/ws'),
          origin: _profile.origin,
        ),
        throwsA(isA<TimeoutException>()),
      );
      await peerClosed.future.timeout(const Duration(seconds: 3));
    });
  });

  test(
    'uses exact Origin, authenticates, requests data, and refreshes auth',
    () async {
      final _FakeConnector connector = _FakeConnector();
      int credentialLoads = 0;
      final PterodactylConsoleSession session = PterodactylConsoleSession(
        profile: _profile,
        serverIdentifier: 'abc123',
        connector: connector,
        loadCredentials: (String identifier) async {
          expect(identifier, 'abc123');
          credentialLoads++;
          return _credentials('token-$credentialLoads');
        },
      );
      final List<PterodactylConsoleEvent> events = <PterodactylConsoleEvent>[];
      final StreamSubscription<PterodactylConsoleEvent> subscription = session
          .events
          .listen(events.add);
      addTearDown(() async {
        await subscription.cancel();
        await session.close();
      });

      final Future<void> connected = session.connect();
      await _pump();

      expect(connector.origin, _profile.origin);
      expect(connector.uri, _credentials('ignored').socketUri);
      expect(_eventNames(connector.socket.sent), <String>['auth']);

      connector.socket.add(<String, Object?>{'event': 'auth success'});
      await connected;
      await _pump();
      expect(_eventNames(connector.socket.sent), <String>[
        'auth',
        'send logs',
        'send stats',
      ]);

      connector.socket.add(<String, Object?>{'event': 'token expiring'});
      await _pump();
      expect(credentialLoads, 2);
      expect(_eventNames(connector.socket.sent), <String>[
        'auth',
        'send logs',
        'send stats',
        'auth',
      ]);
      expect(connector.socket.sent.last, contains('token-2'));
      expect(events, contains(isA<PterodactylConsoleTokenExpiring>()));

      // A refreshed token re-authenticates the same socket; replaying the
      // log history here would reprint it every few minutes.
      connector.socket.add(<String, Object?>{'event': 'auth success'});
      await _pump();
      expect(_eventNames(connector.socket.sent), <String>[
        'auth',
        'send logs',
        'send stats',
        'auth',
        'send stats',
      ]);
    },
  );

  test('requests history again only after a reconnect', () async {
    final _FakeConnector connector = _FakeConnector();
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      reconnectInitialDelay: const Duration(milliseconds: 1),
      reconnectMaximumDelay: const Duration(milliseconds: 2),
      loadCredentials: (String _) async => _credentials('token'),
    );
    addTearDown(session.close);

    final Future<void> connected = session.connect();
    await _pump();
    final _FakeSocket original = connector.socket;
    original.add(<String, Object?>{'event': 'auth success'});
    await connected;
    await original.close();
    await _waitUntil(() => connector.sockets.length == 2);
    final _FakeSocket replacement = connector.socket;
    replacement.add(<String, Object?>{'event': 'auth success'});
    await _pump();

    expect(_eventNames(replacement.sent), <String>[
      'auth',
      'send logs',
      'send stats',
    ]);
  });

  test(
    'a refresh that loses its socket leaves no orphaned authentication',
    () async {
      final _FakeConnector connector = _FakeConnector();
      final Completer<void> refreshStarted = Completer<void>();
      final Completer<PterodactylWebsocketCredentials> refreshCredentials =
          Completer<PterodactylWebsocketCredentials>();
      int credentialLoads = 0;
      final PterodactylConsoleSession session = PterodactylConsoleSession(
        profile: _profile,
        serverIdentifier: 'abc123',
        connector: connector,
        reconnectInitialDelay: const Duration(days: 1),
        reconnectMaximumDelay: const Duration(days: 1),
        loadCredentials: (String _) {
          credentialLoads++;
          if (credentialLoads == 2) {
            refreshStarted.complete();
            return refreshCredentials.future;
          }
          return Future<PterodactylWebsocketCredentials>.value(
            _credentials('token-$credentialLoads'),
          );
        },
      );
      final Completer<void> reconnecting = Completer<void>();
      final StreamSubscription<PterodactylConsoleEvent> subscription = session
          .events
          .listen((PterodactylConsoleEvent event) {
            if (event case PterodactylConsoleConnectionEvent(
              state: PterodactylConsoleConnectionState.reconnecting,
            )) {
              if (!reconnecting.isCompleted) reconnecting.complete();
            }
          });
      addTearDown(subscription.cancel);

      final Future<void> connected = session.connect();
      await _pump();
      final _FakeSocket original = connector.socket;
      original.add(<String, Object?>{'event': 'auth success'});
      await connected;

      original.add(<String, Object?>{'event': 'token expiring'});
      await refreshStarted.future.timeout(const Duration(milliseconds: 250));
      await original.close();
      refreshCredentials.complete(_credentials('token-2'));
      await reconnecting.future.timeout(const Duration(milliseconds: 250));

      // The test zone fails on any unhandled asynchronous error raised here.
      await session.close().timeout(const Duration(milliseconds: 250));
      await _pump();
      expect(connector.sockets, hasLength(1));
    },
  );

  for (final int statusCode in <int>[401, 403, 404]) {
    test('stops reconnecting with the reason after HTTP $statusCode', () async {
      final _FakeConnector connector = _FakeConnector();
      int credentialLoads = 0;
      final PterodactylConsoleSession session = PterodactylConsoleSession(
        profile: _profile,
        serverIdentifier: 'abc123',
        connector: connector,
        reconnectInitialDelay: const Duration(milliseconds: 1),
        reconnectMaximumDelay: const Duration(milliseconds: 2),
        loadCredentials: (String _) async {
          credentialLoads++;
          if (credentialLoads == 1) return _credentials('token');
          throw _apiError(statusCode);
        },
      );
      final List<PterodactylConsoleConnectionEvent> states =
          <PterodactylConsoleConnectionEvent>[];
      final StreamSubscription<PterodactylConsoleEvent> subscription = session
          .events
          .listen((PterodactylConsoleEvent event) {
            if (event is PterodactylConsoleConnectionEvent) states.add(event);
          });
      addTearDown(subscription.cancel);

      final Future<void> connected = session.connect();
      await _pump();
      connector.socket.add(<String, Object?>{'event': 'auth success'});
      await connected;
      await connector.socket.close();
      await session.done.timeout(const Duration(milliseconds: 250));

      expect(credentialLoads, 2);
      final PterodactylConsoleConnectionEvent ended = states.lastWhere(
        (PterodactylConsoleConnectionEvent event) =>
            event.state == PterodactylConsoleConnectionState.ended,
      );
      expect(ended.message, contains('HTTP $statusCode'));
    });
  }

  test('keeps reconnecting through a rate limit', () async {
    final _FakeConnector connector = _FakeConnector();
    int credentialLoads = 0;
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      reconnectInitialDelay: const Duration(milliseconds: 1),
      reconnectMaximumDelay: const Duration(milliseconds: 2),
      loadCredentials: (String _) async {
        credentialLoads++;
        if (credentialLoads == 2) throw _apiError(429);
        return _credentials('token-$credentialLoads');
      },
    );
    addTearDown(session.close);

    final Future<void> connected = session.connect();
    await _pump();
    connector.socket.add(<String, Object?>{'event': 'auth success'});
    await connected;
    await connector.socket.close();
    await _waitUntil(() => connector.sockets.length == 2);

    expect(credentialLoads, 3);
  });

  test('keeps reconnecting while the server is busy and says why', () async {
    final _FakeConnector connector = _FakeConnector();
    int credentialLoads = 0;
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      reconnectInitialDelay: const Duration(milliseconds: 1),
      reconnectMaximumDelay: const Duration(milliseconds: 2),
      loadCredentials: (String _) async {
        credentialLoads++;
        if (credentialLoads == 2 || credentialLoads == 3) {
          throw _apiError(HttpStatus.conflict);
        }
        return _credentials('token-$credentialLoads');
      },
    );
    final List<PterodactylConsoleConnectionEvent> states =
        <PterodactylConsoleConnectionEvent>[];
    final StreamSubscription<PterodactylConsoleEvent> subscription = session
        .events
        .listen((PterodactylConsoleEvent event) {
          if (event is PterodactylConsoleConnectionEvent) states.add(event);
        });
    addTearDown(() async {
      await subscription.cancel();
      await session.close();
    });

    final Future<void> connected = session.connect();
    await _pump();
    connector.socket.add(<String, Object?>{'event': 'auth success'});
    await connected;
    await connector.socket.close();
    await _waitUntil(() => connector.sockets.length == 2);

    expect(credentialLoads, 4);
    expect(
      states.where(
        (PterodactylConsoleConnectionEvent event) =>
            event.state == PterodactylConsoleConnectionState.ended,
      ),
      isEmpty,
    );
    expect(
      states.where(
        (PterodactylConsoleConnectionEvent event) =>
            event.state == PterodactylConsoleConnectionState.disconnected &&
            (event.message ?? '').contains('installing'),
      ),
      hasLength(1),
    );
  });

  test('a reconnect shows only log lines that were not shown yet', () async {
    final _FakeConnector connector = _FakeConnector();
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      reconnectInitialDelay: const Duration(milliseconds: 1),
      reconnectMaximumDelay: const Duration(milliseconds: 2),
      loadCredentials: (String _) async => _credentials('token'),
    );
    final List<String> shown = <String>[];
    final StreamSubscription<PterodactylConsoleEvent> subscription = session
        .events
        .listen((PterodactylConsoleEvent event) {
          if (event is PterodactylConsoleOutput) shown.addAll(event.lines);
        });
    addTearDown(() async {
      await subscription.cancel();
      await session.close();
    });
    void output(_FakeSocket socket, List<String> lines) {
      for (final String line in lines) {
        socket.add(<String, Object?>{
          'event': 'console output',
          'args': <Object?>[line],
        });
      }
    }

    final Future<void> connected = session.connect();
    await _pump();
    final _FakeSocket original = connector.socket;
    original.add(<String, Object?>{'event': 'auth success'});
    await connected;
    output(original, <String>['[10:00:01] one', '[10:00:02] two']);
    await original.close();
    await _waitUntil(() => connector.sockets.length == 2);
    final _FakeSocket replacement = connector.socket;
    replacement.add(<String, Object?>{'event': 'auth success'});
    await _pump();
    output(replacement, <String>[
      '[10:00:01] one',
      '[10:00:02] two',
      '[10:00:03] three',
    ]);

    expect(shown, <String>[
      '[10:00:01] one',
      '[10:00:02] two',
      '[10:00:03] three',
    ]);
  });

  test('a token refresh rejected with HTTP 403 ends the session', () async {
    final _FakeConnector connector = _FakeConnector();
    int credentialLoads = 0;
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      reconnectInitialDelay: const Duration(milliseconds: 1),
      reconnectMaximumDelay: const Duration(milliseconds: 2),
      loadCredentials: (String _) async {
        credentialLoads++;
        if (credentialLoads == 1) return _credentials('token');
        throw _apiError(403);
      },
    );
    final List<PterodactylConsoleConnectionState> states =
        <PterodactylConsoleConnectionState>[];
    final StreamSubscription<PterodactylConsoleEvent> subscription = session
        .events
        .listen((PterodactylConsoleEvent event) {
          if (event is PterodactylConsoleConnectionEvent) {
            states.add(event.state);
          }
        });
    addTearDown(subscription.cancel);

    final Future<void> connected = session.connect();
    await _pump();
    connector.socket.add(<String, Object?>{'event': 'auth success'});
    await connected;
    connector.socket.add(<String, Object?>{'event': 'token expired'});
    await session.done.timeout(const Duration(milliseconds: 250));

    expect(credentialLoads, 2);
    expect(states, contains(PterodactylConsoleConnectionState.ended));
    expect(connector.sockets, hasLength(1));
  });

  test('a jwt error fails the first connect without waiting', () async {
    final _FakeConnector connector = _FakeConnector();
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      loadCredentials: (String _) async => _credentials('token'),
    );

    final Future<void> connected = session.connect();
    await _pump();
    connector.socket.add(<String, Object?>{
      'event': 'jwt error',
      'args': <Object?>['jwt: exp claim is invalid'],
    });

    await expectLater(
      connected.timeout(const Duration(milliseconds: 250)),
      throwsA(
        isA<PterodactylConsoleUnavailableException>().having(
          (PterodactylConsoleUnavailableException error) => error.toString(),
          'message',
          contains('jwt: exp claim is invalid'),
        ),
      ),
    );
    await session.done.timeout(const Duration(milliseconds: 250));
  });

  test('a jwt error during reconnect ends the session', () async {
    final _FakeConnector connector = _FakeConnector();
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      reconnectInitialDelay: const Duration(milliseconds: 1),
      reconnectMaximumDelay: const Duration(milliseconds: 2),
      loadCredentials: (String _) async => _credentials('token'),
    );
    String? endedMessage;
    final StreamSubscription<PterodactylConsoleEvent> subscription = session
        .events
        .listen((PterodactylConsoleEvent event) {
          if (event case PterodactylConsoleConnectionEvent(
            state: PterodactylConsoleConnectionState.ended,
            :final String? message,
          )) {
            endedMessage = message;
          }
        });
    addTearDown(subscription.cancel);

    final Future<void> connected = session.connect();
    await _pump();
    connector.socket.add(<String, Object?>{'event': 'auth success'});
    await connected;
    await connector.socket.close();
    await _waitUntil(() => connector.sockets.length == 2);
    connector.socket.add(<String, Object?>{
      'event': 'jwt error',
      'args': <Object?>['jwt: permission denied'],
    });
    await session.done.timeout(const Duration(milliseconds: 250));

    expect(connector.sockets, hasLength(2));
    expect(endedMessage, contains('jwt: permission denied'));
  });

  test('a failed first connect reports the panel reason', () async {
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: _FakeConnector(),
      loadCredentials: (String _) async => throw _apiError(403),
    );

    await expectLater(
      session.connect(),
      throwsA(
        isA<PterodactylConsoleUnavailableException>().having(
          (PterodactylConsoleUnavailableException error) => error.message,
          'message',
          contains('HTTP 403'),
        ),
      ),
    );
  });

  test('an authentication timeout is reported in plain words', () async {
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: _FakeConnector(),
      authenticationTimeout: const Duration(milliseconds: 10),
      loadCredentials: (String _) async => _credentials('token'),
    );

    await expectLater(
      session.connect(),
      throwsA(
        isA<PterodactylConsoleUnavailableException>().having(
          (PterodactylConsoleUnavailableException error) => error.message,
          'message',
          allOf(
            contains('did not authenticate'),
            isNot(contains('TimeoutException')),
          ),
        ),
      ),
    );
  });

  test('sends commands as JSON and closes the socket', () async {
    final _FakeConnector connector = _FakeConnector();
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      loadCredentials: (String _) async => _credentials('token'),
    );

    final Future<void> connected = session.connect();
    await _pump();
    connector.socket.add(<String, Object?>{'event': 'auth success'});
    await connected;
    await session.sendCommand('say hello');
    await session.close();

    final List<Object?> decoded = connector.socket.sent
        .map<Object?>(jsonDecode)
        .toList(growable: false);
    expect(
      decoded.any(
        (Object? frame) =>
            frame is Map<String, Object?> &&
            frame['event'] == 'send command' &&
            frame['args'] is List<Object?> &&
            (frame['args']! as List<Object?>).single == 'say hello',
      ),
      isTrue,
    );
    expect(connector.socket.closed, isTrue);
    expect(connector.socket.listenerCanceledBeforeClose, isFalse);
    expect(connector.socket.listenerCompleted, isTrue);
    await session.close();
    expect(connector.socket.closeCalls, 1);
  });

  test('close and socket completion race remains idempotent', () async {
    final _FakeConnector connector = _FakeConnector();
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      loadCredentials: (String _) async => _credentials('token'),
    );
    int doneCount = 0;
    session.done.then((_) => doneCount++);

    final Future<void> connected = session.connect();
    await _pump();
    connector.socket.add(<String, Object?>{'event': 'auth success'});
    await connected;
    await Future.wait<void>(<Future<void>>[session.close(), session.close()]);
    await session.done;
    await _pump();

    expect(doneCount, 1);
    expect(connector.socket.closeCalls, 1);
  });

  test(
    'reconnects after an authenticated socket drops and keeps commands live',
    () async {
      final _FakeConnector connector = _FakeConnector();
      int credentialLoads = 0;
      final PterodactylConsoleSession session = PterodactylConsoleSession(
        profile: _profile,
        serverIdentifier: 'abc123',
        connector: connector,
        reconnectInitialDelay: const Duration(milliseconds: 10),
        reconnectMaximumDelay: const Duration(milliseconds: 20),
        loadCredentials: (String _) async {
          credentialLoads++;
          return _credentials('token-$credentialLoads');
        },
      );
      final List<PterodactylConsoleConnectionState> states =
          <PterodactylConsoleConnectionState>[];
      final StreamSubscription<PterodactylConsoleEvent> subscription = session
          .events
          .listen((PterodactylConsoleEvent event) {
            if (event is PterodactylConsoleConnectionEvent) {
              states.add(event.state);
            }
          });
      bool done = false;
      session.done.then((_) => done = true);
      addTearDown(() async {
        await subscription.cancel();
        await session.close();
      });

      final Future<void> connected = session.connect();
      await _pump();
      final _FakeSocket original = connector.socket;
      original.add(<String, Object?>{'event': 'auth success'});
      await connected;
      await _pump();

      connector.failuresRemaining = 1;
      await original.close();
      await expectLater(session.sendCommand('list'), throwsStateError);
      await _waitUntil(() => connector.sockets.length == 2);
      expect(done, isFalse);
      expect(states, contains(PterodactylConsoleConnectionState.disconnected));
      expect(states, contains(PterodactylConsoleConnectionState.reconnecting));
      expect(credentialLoads, 3);
      expect(connector.attempts, 3);

      final _FakeSocket replacement = connector.socket;
      expect(_eventNames(replacement.sent), <String>['auth']);
      replacement.add(<String, Object?>{'event': 'auth success'});
      await _waitUntil(
        () =>
            states
                .where(
                  (PterodactylConsoleConnectionState state) =>
                      state == PterodactylConsoleConnectionState.connected,
                )
                .length ==
            2,
      );
      await session.sendCommand('say after restart');

      expect(
        replacement.sent.any(
          (String frame) =>
              (jsonDecode(frame) as Map<String, Object?>)['event'] ==
              'send command',
        ),
        isTrue,
      );
      expect(original.listenerCanceledBeforeClose, isFalse);
    },
  );

  test('recovers when a socket errors without first completing', () async {
    final _FakeConnector connector = _FakeConnector();
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      reconnectInitialDelay: const Duration(milliseconds: 1),
      reconnectMaximumDelay: const Duration(milliseconds: 2),
      loadCredentials: (String _) async => _credentials('token'),
    );
    addTearDown(session.close);

    final Future<void> connected = session.connect();
    await _pump();
    final _FakeSocket original = connector.socket;
    original.add(<String, Object?>{'event': 'auth success'});
    await connected;

    original.addError(StateError('fixture transport failure'));
    await _waitUntil(() => connector.sockets.length == 2);
    final _FakeSocket replacement = connector.socket;
    replacement.add(<String, Object?>{'event': 'auth success'});
    await _pump();
    await session.sendCommand('say recovered');

    expect(original.closed, isTrue);
    expect(_eventNames(replacement.sent), contains('send command'));
  });

  test('recovers when an outbound command exposes a dead transport', () async {
    final _FakeConnector connector = _FakeConnector();
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      reconnectInitialDelay: const Duration(milliseconds: 1),
      reconnectMaximumDelay: const Duration(milliseconds: 2),
      loadCredentials: (String _) async => _credentials('token'),
    );
    addTearDown(session.close);

    final Future<void> connected = session.connect();
    await _pump();
    final _FakeSocket original = connector.socket;
    original.add(<String, Object?>{'event': 'auth success'});
    await connected;
    await _pump();

    original.sendFailures = 1;
    await expectLater(session.sendCommand('list'), throwsStateError);
    await _waitUntil(() => connector.sockets.length == 2);
    final _FakeSocket replacement = connector.socket;
    replacement.add(<String, Object?>{'event': 'auth success'});
    await _pump();
    await session.sendCommand('list');

    expect(original.closed, isTrue);
    expect(_eventNames(replacement.sent), contains('send command'));
  });

  test('close cancels a pending reconnect backoff immediately', () async {
    final _FakeConnector connector = _FakeConnector();
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      reconnectInitialDelay: const Duration(days: 1),
      reconnectMaximumDelay: const Duration(days: 1),
      loadCredentials: (String _) async => _credentials('token'),
    );
    final Completer<void> reconnecting = Completer<void>();
    final StreamSubscription<PterodactylConsoleEvent> subscription = session
        .events
        .listen((PterodactylConsoleEvent event) {
          if (event case PterodactylConsoleConnectionEvent(
            state: PterodactylConsoleConnectionState.reconnecting,
          )) {
            if (!reconnecting.isCompleted) reconnecting.complete();
          }
        });
    addTearDown(subscription.cancel);

    final Future<void> connected = session.connect();
    await _pump();
    final _FakeSocket original = connector.socket;
    original.add(<String, Object?>{'event': 'auth success'});
    await connected;
    await original.close();
    await reconnecting.future.timeout(const Duration(milliseconds: 250));

    await session.close().timeout(const Duration(milliseconds: 250));
    await session.done.timeout(const Duration(milliseconds: 250));
    await _pump();

    expect(connector.sockets, hasLength(1));
  });

  test('serializes token refresh with a simultaneous socket loss', () async {
    final _FakeConnector connector = _FakeConnector();
    final Completer<void> refreshStarted = Completer<void>();
    final Completer<PterodactylWebsocketCredentials> refreshCredentials =
        Completer<PterodactylWebsocketCredentials>();
    int credentialLoads = 0;
    final PterodactylConsoleSession session = PterodactylConsoleSession(
      profile: _profile,
      serverIdentifier: 'abc123',
      connector: connector,
      reconnectInitialDelay: const Duration(milliseconds: 1),
      reconnectMaximumDelay: const Duration(milliseconds: 2),
      loadCredentials: (String _) {
        credentialLoads++;
        if (credentialLoads == 2) {
          refreshStarted.complete();
          return refreshCredentials.future;
        }
        return Future<PterodactylWebsocketCredentials>.value(
          _credentials('token-$credentialLoads'),
        );
      },
    );
    addTearDown(session.close);

    final Future<void> connected = session.connect();
    await _pump();
    final _FakeSocket original = connector.socket;
    original.add(<String, Object?>{'event': 'auth success'});
    await connected;

    original.add(<String, Object?>{'event': 'token expiring'});
    await refreshStarted.future.timeout(const Duration(milliseconds: 250));
    await original.close();
    refreshCredentials.complete(_credentials('token-2'));
    await _waitUntil(() => connector.sockets.length == 2);

    final _FakeSocket replacement = connector.socket;
    replacement.add(<String, Object?>{'event': 'auth success'});
    await _pump();
    await session.sendCommand('say serialized');

    expect(credentialLoads, 3);
    expect(connector.attempts, 2);
    expect(original.closed, isTrue);
    expect(_eventNames(replacement.sent), contains('send command'));
  });

  test(
    'reconnects when auth succeeds immediately before transport loss',
    () async {
      final _FakeConnector connector = _FakeConnector();
      final PterodactylConsoleSession session = PterodactylConsoleSession(
        profile: _profile,
        serverIdentifier: 'abc123',
        connector: connector,
        reconnectInitialDelay: const Duration(milliseconds: 1),
        reconnectMaximumDelay: const Duration(milliseconds: 2),
        loadCredentials: (String _) async => _credentials('token'),
      );
      addTearDown(session.close);

      final Future<void> connected = session.connect();
      await _pump();
      final _FakeSocket original = connector.socket;
      original.add(<String, Object?>{'event': 'auth success'});
      final Future<void> originalClosed = original.close();
      await connected;
      await originalClosed;
      await _waitUntil(() => connector.sockets.length == 2);

      final _FakeSocket replacement = connector.socket;
      replacement.add(<String, Object?>{'event': 'auth success'});
      await _pump();
      await session.sendCommand('say still attached');

      expect(_eventNames(replacement.sent), contains('send command'));
    },
  );

  test(
    'retires the previous socket when endpoint refresh auth fails',
    () async {
      final _FakeConnector connector = _FakeConnector();
      int credentialLoads = 0;
      final PterodactylConsoleSession session = PterodactylConsoleSession(
        profile: _profile,
        serverIdentifier: 'abc123',
        connector: connector,
        loadCredentials: (String _) async {
          credentialLoads++;
          return _credentialsAt(
            'token-$credentialLoads',
            credentialLoads == 1
                ? 'node-one.example.test'
                : 'node-two.example.test',
          );
        },
      );

      final Future<void> connected = session.connect();
      await _pump();
      final _FakeSocket original = connector.socket;
      original.add(<String, Object?>{'event': 'auth success'});
      await connected;
      await _pump();

      original.add(<String, Object?>{'event': 'token expiring'});
      await _pump();
      final _FakeSocket replacement = connector.socket;
      expect(replacement, isNot(same(original)));
      await replacement.close();
      await session.close();
      await session.done;

      expect(original.closed, isTrue);
      expect(original.listenerCanceledBeforeClose, isFalse);
      expect(replacement.closed, isTrue);
    },
  );
}

final PterodactylProfile _profile = PterodactylProfile(
  id: 'dev',
  name: 'Development',
  panelUri: Uri.parse('https://dev.volmitsoftware.com'),
);

PterodactylApiException _apiError(int statusCode) => PterodactylApiException(
  statusCode: statusCode,
  method: 'GET',
  uri: Uri.parse(
    'https://dev.volmitsoftware.com/api/client/servers/abc123/websocket',
  ),
  message: pterodactylApiErrorMessage(statusCode, null),
);

PterodactylWebsocketCredentials _credentials(String token) =>
    _credentialsAt(token, 'node.example.test');

PterodactylWebsocketCredentials _credentialsAt(String token, String host) =>
    PterodactylWebsocketCredentials.fromJson(<String, Object?>{
      'token': token,
      'socket': 'wss://$host/api/servers/server/ws',
    });

List<String> _eventNames(List<String> frames) => frames
    .map(
      (String frame) =>
          (jsonDecode(frame) as Map<String, Object?>)['event']! as String,
    )
    .toList(growable: false);

Future<void> _pump() async {
  await Future<void>.delayed(Duration.zero);
  await Future<void>.delayed(Duration.zero);
}

Future<void> _waitUntil(bool Function() predicate) async {
  final DateTime deadline = DateTime.now().add(const Duration(seconds: 1));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Timed out waiting for console test state.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

final class _FakeConnector implements PterodactylConsoleSocketConnector {
  final List<_FakeSocket> sockets = <_FakeSocket>[];
  int attempts = 0;
  int failuresRemaining = 0;
  Uri? uri;
  String? origin;

  _FakeSocket get socket => sockets.last;

  @override
  Future<PterodactylConsoleSocket> connect(
    Uri socketUri, {
    required String origin,
  }) async {
    attempts++;
    if (failuresRemaining > 0) {
      failuresRemaining--;
      throw StateError('fixture connect failure');
    }
    uri = socketUri;
    this.origin = origin;
    final _FakeSocket socket = _FakeSocket();
    sockets.add(socket);
    return socket;
  }
}

final class _FakeSocket implements PterodactylConsoleSocket {
  late final StreamController<Object?> controller = StreamController<Object?>(
    sync: true,
    onCancel: () {
      if (!closeEntered) listenerCanceledBeforeClose = true;
    },
  );
  final List<String> sent = <String>[];
  bool closed = false;
  bool listenerCanceledBeforeClose = false;
  bool listenerCompleted = false;
  bool closeEntered = false;
  int closeCalls = 0;
  int sendFailures = 0;

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  Stream<Object?> get messages => controller.stream;

  void add(Map<String, Object?> event) => controller.add(jsonEncode(event));

  void addError(Object error) => controller.addError(error);

  @override
  Future<void> sendText(String text) async {
    if (sendFailures > 0) {
      sendFailures--;
      throw StateError('fixture send failure');
    }
    sent.add(text);
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    closeCalls++;
    closed = true;
    closeEntered = true;
    if (!controller.isClosed) {
      await controller.close();
      listenerCompleted = true;
    }
  }
}
