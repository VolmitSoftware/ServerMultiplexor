import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/pterodactyl/pterodactyl_client.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_errors.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_models.dart';
import 'package:test/test.dart';

import '../../support/test_certificates.dart';

void main() {
  test('lists typed Client servers and public allocations', () async {
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(
        200,
        File(
          'test/services/pterodactyl/fixtures/client_servers.json',
        ).readAsStringSync(),
      ),
    ]);

    final List<PterodactylClientServer> servers = await _client(
      transport,
    ).listAllClientServers();

    expect(servers.single.name, 'Survival');
    expect(servers.single.primaryAllocation?.endpoint, 'mc.example.test:25565');
    expect(transport.requests.single.uri.path, '/control/api/client');
    expect(transport.requests.single.uri.queryParameters['per_page'], '100');
    expect(
      transport.requests.single.headers[HttpHeaders.authorizationHeader],
      'Bearer client-secret',
    );
  });

  test('requests whole-panel inventory with the admin-all scope', () async {
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(
        200,
        File(
          'test/services/pterodactyl/fixtures/client_servers.json',
        ).readAsStringSync(),
      ),
    ]);

    await _client(
      transport,
    ).listAllClientServers(scope: PterodactylClientServerScope.adminAll);

    expect(transport.requests.single.uri.queryParameters['type'], 'admin-all');
  });

  test('parses nullable Client server feature limits', () async {
    final Map<String, Object?> fixture =
        jsonDecode(
              File(
                'test/services/pterodactyl/fixtures/client_servers.json',
              ).readAsStringSync(),
            )
            as Map<String, Object?>;
    final List<Object?> data = fixture['data']! as List<Object?>;
    final Map<String, Object?> resource = data.single! as Map<String, Object?>;
    final Map<String, Object?> attributes =
        resource['attributes']! as Map<String, Object?>;
    attributes['feature_limits'] = <String, Object?>{
      'databases': null,
      'allocations': null,
      'backups': null,
    };
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(200, jsonEncode(fixture)),
    ]);

    final PterodactylFeatureLimits limits = (await _client(
      transport,
    ).listAllClientServers()).single.featureLimits;

    expect(limits.databases, isNull);
    expect(limits.allocations, isNull);
    expect(limits.backups, isNull);
  });

  test('parses resources and sends power and console actions', () async {
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(200, _resourceResponse()),
      const _Reply(204, ''),
      const _Reply(204, ''),
    ]);
    final PterodactylClient client = _client(transport);

    final PterodactylResourceUsage usage = await client.getServerResources(
      'abc123',
    );
    await client.sendPowerSignal('abc123', PterodactylPowerSignal.restart);
    await client.sendConsoleCommand('abc123', 'say hello');

    expect(usage.uptime, const Duration(seconds: 4));
    expect(jsonDecode(transport.requests[1].body!), <String, Object?>{
      'signal': 'restart',
    });
    expect(jsonDecode(transport.requests[2].body!), <String, Object?>{
      'command': 'say hello',
    });
  });

  test('gets redacted secure WebSocket credentials', () async {
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(
        200,
        File(
          'test/services/pterodactyl/fixtures/websocket.json',
        ).readAsStringSync(),
      ),
    ]);

    final PterodactylWebsocketCredentials credentials = await _client(
      transport,
    ).getServerWebsocketCredentials('abc123');

    expect(
      credentials.socketUri,
      Uri.parse(
        'wss://node.example.test:8080/api/servers/00000000-0000-0000-0000-000000000042/ws',
      ),
    );
    expect(credentials.token, 'eyJhbGciOiJIUzI1NiJ9.fixture.signature');
    expect(credentials.toString(), contains('[REDACTED]'));
    expect(credentials.toString(), isNot(contains(credentials.token)));
    expect(
      transport.requests.single.uri.path,
      '/control/api/client/servers/abc123/websocket',
    );
    expect(
      transport.requests.single.headers[HttpHeaders.authorizationHeader],
      'Bearer client-secret',
    );
  });

  test('rejects insecure WebSocket responses without leaking their token', () {
    const String responseToken = 'one-time-token-do-not-leak';
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(
        200,
        jsonEncode(<String, Object?>{
          'data': <String, Object?>{
            'token': responseToken,
            'socket': 'ws://127.0.0.1:8080/api/servers/server/ws',
          },
        }),
      ),
    ]);

    expect(
      () => _client(transport).getServerWebsocketCredentials('abc123'),
      throwsA(
        isA<PterodactylProtocolException>().having(
          (PterodactylProtocolException error) => error.toString(),
          'text',
          isNot(contains(responseToken)),
        ),
      ),
    );
  });

  test(
    'gets the Client account and manages canonical SSH public keys',
    () async {
      final String canonicalKey = PterodactylAccountSshKey.normalizePublicKey(
        _ed25519PublicKey,
      );
      final String sshKeyResponse = jsonEncode(<String, Object?>{
        'object': 'ssh_key',
        'attributes': _sshKeyAttributes(canonicalKey),
      });
      final _FakeTransport transport = _FakeTransport(<_Reply>[
        _Reply(
          200,
          jsonEncode(<String, Object?>{
            'object': 'user',
            'attributes': <String, Object?>{'username': 'panel-user'},
          }),
        ),
        _Reply(
          200,
          jsonEncode(<String, Object?>{
            'object': 'list',
            'data': <Object?>[
              jsonDecode(sshKeyResponse) as Map<String, Object?>,
            ],
          }),
        ),
        _Reply(200, sshKeyResponse),
      ]);
      final PterodactylClient client = _client(transport);

      final PterodactylAccount account = await client.getAccount();
      final List<PterodactylAccountSshKey> keys = await client
          .listAccountSshKeys();
      final PterodactylAccountSshKey created = await client.createAccountSshKey(
        name: '  Multiplexor SMB  ',
        publicKey: _ed25519PublicKey,
      );

      expect(account.username, 'panel-user');
      expect(keys.single.publicKey, canonicalKey);
      expect(created.fingerprint, 'SHA256:fixture');
      expect(transport.requests.map((request) => request.uri.path), <String>[
        '/control/api/client/account',
        '/control/api/client/account/ssh-keys',
        '/control/api/client/account/ssh-keys',
      ]);
      expect(jsonDecode(transport.requests[2].body!), <String, Object?>{
        'name': 'Multiplexor SMB',
        'public_key': canonicalKey,
      });
      expect(
        transport.requests.every(
          (PterodactylTransportRequest request) =>
              request.headers[HttpHeaders.authorizationHeader] ==
              'Bearer client-secret',
        ),
        isTrue,
      );
    },
  );

  test('gets template fields and creates an Application server', () async {
    final String response = jsonEncode(<String, Object?>{
      'object': 'server',
      'attributes': _applicationServerAttributes(),
    });
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(200, response),
      _Reply(201, response),
    ]);
    final PterodactylClient client = _client(transport);

    final PterodactylApplicationServer template = await client
        .getApplicationServer(9);
    await client.createApplicationServer(
      PterodactylCreateServerRequest(
        name: 'Clone',
        ownerId: template.ownerId,
        eggId: template.eggId,
        dockerImage: template.image,
        startup: template.startup,
        environment: template.environment,
        limits: template.limits,
        featureLimits: template.featureLimits,
        defaultAllocationId: 77,
      ),
    );

    expect(template.startup, 'java -jar server.jar');
    expect(template.environment['SERVER_JARFILE'], 'server.jar');
    expect(template.environment['P_SERVER_ALLOCATION_LIMIT'], '2');
    expect(template.featureLimits.databases, isNull);
    expect(template.featureLimits.allocations, isNull);
    expect(template.featureLimits.backups, isNull);
    final Map<String, Object?> payload =
        jsonDecode(transport.requests[1].body!) as Map<String, Object?>;
    expect(payload['allocation'], <String, Object?>{'default': 77});
    expect(payload['environment'], template.environment);
    expect(payload['feature_limits'], <String, Object?>{
      'databases': null,
      'allocations': null,
      'backups': null,
    });
    expect(
      transport.requests[1].headers[HttpHeaders.authorizationHeader],
      'Bearer application-secret',
    );
  });

  test('reads server permissions and gates Client settings metadata', () async {
    final Map<String, Object?> attributes = _clientServerAttributes();
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(
        200,
        jsonEncode(<String, Object?>{
          'object': 'server',
          'attributes': attributes,
          'meta': <String, Object?>{
            'is_server_owner': false,
            'user_permissions': <String>['settings.rename', 'startup.update'],
          },
        }),
      ),
    ]);

    final PterodactylClientServerAccess access = await _client(
      transport,
    ).getClientServerAccess('abc123');

    expect(access.isOwner, isFalse);
    expect(access.allows(PterodactylServerPermission.settingsRename), isTrue);
    expect(
      access.allows(PterodactylServerPermission.settingsReinstall),
      isFalse,
    );
  });

  test('reads paginated server activity newest first', () async {
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(
        200,
        jsonEncode(<String, Object?>{
          'object': 'list',
          'data': <Object?>[
            <String, Object?>{
              'object': 'activity_log',
              'attributes': <String, Object?>{
                'id': 'event-id',
                'batch': null,
                'event': 'server:settings.rename',
                'is_api': true,
                'ip': null,
                'description': null,
                'properties': null,
                'has_additional_metadata': false,
                'timestamp': '2026-08-12T16:30:00+00:00',
              },
            },
          ],
          'meta': <String, Object?>{
            'pagination': <String, Object?>{
              'total': 1,
              'count': 1,
              'per_page': 10,
              'current_page': 2,
              'total_pages': 2,
            },
          },
        }),
      ),
    ]);

    final PterodactylPage<PterodactylActivity> page = await _client(
      transport,
    ).listServerActivity('abc123', page: 2, perPage: 10);

    expect(page.items.single.event, 'server:settings.rename');
    expect(page.items.single.description, isEmpty);
    expect(page.items.single.properties, isEmpty);
    expect(transport.requests.single.uri.queryParameters, <String, String>{
      'page': '2',
      'per_page': '10',
      'sort': '-timestamp',
    });
  });

  test('parses startup variables and Docker image metadata', () async {
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(
        200,
        jsonEncode(<String, Object?>{
          'object': 'list',
          'data': <Object?>[
            <String, Object?>{
              'object': 'egg_variable',
              'attributes': _startupVariableAttributes(),
            },
          ],
          'meta': <String, Object?>{
            'startup_command': 'java -jar paper.jar',
            'raw_startup_command': 'java -jar {{SERVER_JARFILE}}',
            'docker_images': <String, Object?>{
              'Java 21': 'ghcr.io/pterodactyl/yolks:java_21',
              'Java 17': 'ghcr.io/pterodactyl/yolks:java_17',
            },
          },
        }),
      ),
    ]);

    final PterodactylServerStartup startup = await _client(
      transport,
    ).getServerStartup('abc123');

    expect(startup.startupCommand, 'java -jar paper.jar');
    expect(startup.rawStartupCommand, 'java -jar {{SERVER_JARFILE}}');
    expect(
      startup.dockerImages['Java 21'],
      'ghcr.io/pterodactyl/yolks:java_21',
    );
    expect(startup.variables.single.environmentVariable, 'SERVER_JARFILE');
  });

  test('loads unpaginated Application eggs with variable defaults', () async {
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(
        200,
        jsonEncode(<String, Object?>{
          'object': 'list',
          'data': <Object?>[
            <String, Object?>{
              'object': 'egg',
              'attributes': <String, Object?>{
                'id': 2,
                'uuid': '00000000-0000-0000-0000-000000000002',
                'name': 'Paper',
                'nest': 1,
                'author': 'support@example.test',
                'description': 'Minecraft server',
                'startup': null,
                'docker_images': <String, Object?>{
                  'Java 21': 'ghcr.io/pterodactyl/yolks:java_21',
                },
                'relationships': <String, Object?>{
                  'variables': <String, Object?>{
                    'data': <Object?>[
                      <String, Object?>{
                        'object': 'egg_variable',
                        'attributes': <String, Object?>{
                          'name': 'Server Jar File',
                          'env_variable': 'SERVER_JARFILE',
                          'default_value': 'server.jar',
                          'rules': 'required|string',
                          'user_editable': true,
                          'user_viewable': true,
                        },
                      },
                    ],
                  },
                },
              },
            },
          ],
        }),
      ),
    ]);

    final List<PterodactylEgg> eggs = await _client(
      transport,
    ).listAllNestEggs(1);

    expect(eggs.single.name, 'Paper');
    expect(eggs.single.startup, isNull);
    expect(eggs.single.variables.single.defaultValue, 'server.jar');
    expect(eggs.single.variables.single.isRequired, isTrue);
    expect(
      transport.requests.single.uri.queryParameters['include'],
      'variables',
    );
  });

  test('sends Client lifecycle and editable startup operations', () async {
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      const _Reply(204, ''),
      const _Reply(202, ''),
      const _Reply(204, ''),
      _Reply(
        200,
        jsonEncode(<String, Object?>{
          'object': 'egg_variable',
          'attributes': _startupVariableAttributes(),
          'meta': <String, Object?>{
            'startup_command': 'java -jar paper.jar',
            'raw_startup_command': 'java -jar {{SERVER_JARFILE}}',
          },
        }),
      ),
    ]);
    final PterodactylClient client = _client(transport);

    await client.renameServer(
      'abc123',
      name: 'Renamed',
      description: 'New description',
    );
    await client.reinstallServer('abc123');
    await client.setServerDockerImage('abc123', 'java:21');
    final PterodactylStartupVariable variable = await client
        .updateServerStartupVariable(
          'abc123',
          key: 'SERVER_JARFILE',
          value: 'paper.jar',
        );

    expect(variable.serverValue, 'paper.jar');
    expect(transport.requests.map((request) => request.method), <String>[
      'POST',
      'POST',
      'PUT',
      'PUT',
    ]);
    expect(jsonDecode(transport.requests[0].body!), <String, Object?>{
      'name': 'Renamed',
      'description': 'New description',
    });
    expect(jsonDecode(transport.requests[3].body!), <String, Object?>{
      'key': 'SERVER_JARFILE',
      'value': 'paper.jar',
    });
  });

  test('sends complete Application lifecycle update payloads', () async {
    final String response = jsonEncode(<String, Object?>{
      'object': 'server',
      'attributes': _applicationServerAttributes(),
    });
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(200, response),
      _Reply(200, response),
      _Reply(200, response),
      const _Reply(204, ''),
      const _Reply(204, ''),
    ]);
    final PterodactylClient client = _client(transport);
    final PterodactylApplicationServer current =
        PterodactylApplicationServer.fromJson(_applicationServerAttributes());

    await client.updateApplicationServerDetails(
      current.id,
      PterodactylUpdateServerDetailsRequest.fromServer(
        current,
        name: 'Renamed',
      ),
    );
    await client.updateApplicationServerBuild(
      current.id,
      PterodactylUpdateServerBuildRequest(
        defaultAllocationId: current.allocationId,
        limits: current.limits,
        featureLimits: current.featureLimits,
        oomDisabled: current.limits.oomDisabled,
      ),
    );
    await client.updateApplicationServerStartup(
      current.id,
      PterodactylUpdateServerStartupRequest(
        startup: current.startup,
        environment: current.environment,
        eggId: current.eggId,
        dockerImage: current.image,
        skipScripts: current.skipScripts,
      ),
    );
    await client.reinstallApplicationServer(current.id);
    await client.deleteApplicationServer(current.id, force: true);

    final Map<String, Object?> build =
        jsonDecode(transport.requests[1].body!) as Map<String, Object?>;
    expect(jsonDecode(transport.requests[0].body!), <String, Object?>{
      'external_id': null,
      'name': 'Renamed',
      'user': 5,
      'description': '',
    });
    expect(build['limits'], <String, Object?>{
      ...current.limits.toJson(),
      'threads': null,
    });
    expect(build['feature_limits'], current.featureLimits.toJson());
    expect(jsonDecode(transport.requests[2].body!), <String, Object?>{
      'startup': 'java -jar server.jar',
      'environment': <String, Object?>{
        'SERVER_JARFILE': 'server.jar',
        'P_SERVER_ALLOCATION_LIMIT': '2',
      },
      'egg': 2,
      'image': 'ghcr.io/pterodactyl/yolks:java_21',
      'skip_scripts': false,
    });
    expect(transport.requests.map((request) => request.uri.path), <String>[
      '/control/api/application/servers/9/details',
      '/control/api/application/servers/9/build',
      '/control/api/application/servers/9/startup',
      '/control/api/application/servers/9/reinstall',
      '/control/api/application/servers/9/force',
    ]);
  });

  test('marks free allocations and formats IPv6 endpoints', () async {
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      _Reply(200, _allocationResponse()),
    ]);

    final PterodactylAllocation allocation = (await _client(
      transport,
    ).listNodeAllocations(3)).items.single;

    expect(allocation.isFree, isTrue);
    expect(allocation.endpoint, '[2001:db8::1]:25565');
  });

  test('requires HTTPS and does not expose response bodies', () async {
    expect(
      () => PterodactylClient(
        baseUri: Uri.parse('http://panel.example.test'),
        clientKey: 'secret',
      ),
      throwsA(isA<PterodactylConfigurationException>()),
    );
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      const _Reply(500, 'environment PASSWORD=do-not-leak'),
    ]);

    expect(
      () => _client(transport).getServerResources('abc123'),
      throwsA(
        isA<PterodactylApiException>()
            .having(
              (PterodactylApiException error) => error.toString(),
              'text',
              isNot(contains('do-not-leak')),
            )
            .having(
              (PterodactylApiException error) => error.toString(),
              'text',
              isNot(contains('client-secret')),
            ),
      ),
    );
  });

  test('SSH key failures never expose request or response key material', () {
    const String responseKey = 'ssh-ed25519 response-key-do-not-leak';
    final _FakeTransport transport = _FakeTransport(<_Reply>[
      const _Reply(422, 'public_key=ssh-ed25519 response-key-do-not-leak'),
    ]);

    expect(
      () => _client(
        transport,
      ).createAccountSshKey(name: 'Multiplexor', publicKey: _ed25519PublicKey),
      throwsA(
        isA<PterodactylApiException>()
            .having(
              (PterodactylApiException error) => error.toString(),
              'text',
              isNot(contains(responseKey)),
            )
            .having(
              (PterodactylApiException error) => error.toString(),
              'text',
              isNot(contains(_ed25519PublicKey)),
            ),
      ),
    );
  });

  test('Dart IO transport does not follow redirects', () async {
    final HttpServer server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    int destinationHits = 0;
    server.listen((HttpRequest request) async {
      if (request.uri.path == '/redirect') {
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          '/destination',
        );
      } else {
        destinationHits++;
      }
      await request.response.close();
    });
    final DartIoPterodactylTransport transport = DartIoPterodactylTransport();
    addTearDown(() async {
      transport.close();
      await server.close(force: true);
    });

    final PterodactylTransportResponse response = await transport.send(
      PterodactylTransportRequest(
        method: 'GET',
        uri: Uri.parse(
          'http://${server.address.address}:${server.port}/redirect',
        ),
        headers: const <String, String>{},
      ),
    );

    expect(response.statusCode, HttpStatus.found);
    expect(destinationHits, 0);
  });

  group('Dart IO transport failures', () {
    late final TestCertificates certificates;

    setUpAll(() async {
      certificates = await TestCertificates.create();
    });
    tearDownAll(() => certificates.delete());

    Future<HttpServer> secureServer() async {
      final SecurityContext context = SecurityContext()
        ..useCertificateChain(certificates.leafCertificate)
        ..usePrivateKey(certificates.leafKey);
      final HttpServer server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        context,
      );
      server.listen((HttpRequest request) async {
        request.response.write('{}');
        await request.response.close();
      });
      addTearDown(() => server.close(force: true));
      return server;
    }

    PterodactylTransportRequest get(Uri uri) => PterodactylTransportRequest(
      method: 'GET',
      uri: uri,
      headers: const <String, String>{},
    );

    test('names an untrusted certificate and the --ca remedy', () async {
      final HttpServer server = await secureServer();
      final DartIoPterodactylTransport transport = DartIoPterodactylTransport();
      addTearDown(transport.close);

      await expectLater(
        transport.send(get(Uri.parse('https://127.0.0.1:${server.port}/'))),
        throwsA(
          isA<PterodactylConnectionException>()
              .having(
                (PterodactylConnectionException error) => error.failure,
                'failure',
                PterodactylConnectionFailure.certificate,
              )
              .having(
                (PterodactylConnectionException error) => error.message,
                'message',
                allOf(contains('not trusted'), contains('--ca <pem>')),
              ),
        ),
      );
    });

    test('a plain HTTP port is a TLS failure, not a certificate', () async {
      final HttpServer plain = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      plain.listen((HttpRequest request) => request.response.close());
      addTearDown(() => plain.close(force: true));
      final DartIoPterodactylTransport transport = DartIoPterodactylTransport();
      addTearDown(transport.close);

      await expectLater(
        transport.send(get(Uri.parse('https://127.0.0.1:${plain.port}/'))),
        throwsA(
          isA<PterodactylConnectionException>()
              .having(
                (PterodactylConnectionException error) => error.failure,
                'failure',
                PterodactylConnectionFailure.tls,
              )
              .having(
                (PterodactylConnectionException error) => error.message,
                'message',
                allOf(
                  contains('TLS handshake with 127.0.0.1 failed'),
                  contains('HTTPS port'),
                  isNot(contains('--ca')),
                ),
              ),
        ),
      );
    });

    test('trusts a private CA passed as a PEM file', () async {
      final HttpServer server = await secureServer();
      final DartIoPterodactylTransport transport = DartIoPterodactylTransport(
        trustedCertificatePath: certificates.authorityCertificate,
      );
      addTearDown(transport.close);

      final PterodactylTransportResponse response = await transport.send(
        get(Uri.parse('https://127.0.0.1:${server.port}/')),
      );

      expect(response.statusCode, HttpStatus.ok);
    });

    test('rejects an unreadable CA file as configuration', () {
      expect(
        () => DartIoPterodactylTransport(
          trustedCertificatePath: '/nonexistent/multiplexor-ca.pem',
        ),
        throwsA(
          isA<PterodactylConfigurationException>().having(
            (PterodactylConfigurationException error) => error.message,
            'message',
            contains('/nonexistent/multiplexor-ca.pem'),
          ),
        ),
      );
    });

    test('a DER CA file names the file and the PEM conversion', () {
      final String pem = File(
        certificates.authorityCertificate,
      ).readAsStringSync();
      final String body = pem
          .split('\n')
          .where((String line) => !line.startsWith('-----'))
          .join();
      final Directory directory = Directory.systemTemp.createTempSync(
        'multiplexor-der-ca-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final File der = File('${directory.path}/panel-ca.cer')
        ..writeAsBytesSync(base64.decode(body));

      expect(
        pterodactylCertificateFileProblem(certificates.authorityCertificate),
        isNull,
      );
      expect(
        pterodactylCertificateFileProblem('${directory.path}/missing.pem'),
        contains('does not exist'),
      );
      expect(
        pterodactylCertificateFileProblem(der.path),
        allOf(
          contains('DER'),
          contains('openssl x509 -inform der -in ${der.path} -out'),
        ),
      );
      expect(
        () => DartIoPterodactylTransport(trustedCertificatePath: der.path),
        throwsA(
          isA<PterodactylConfigurationException>()
              .having(
                (PterodactylConfigurationException error) =>
                    error.certificatePath,
                'certificatePath',
                der.path,
              )
              .having(
                (PterodactylConfigurationException error) => error.message,
                'message',
                contains('openssl x509'),
              ),
        ),
      );
    });

    test('names a host that does not resolve', () async {
      final DartIoPterodactylTransport transport = DartIoPterodactylTransport();
      addTearDown(transport.close);

      await expectLater(
        transport.send(get(Uri.parse('https://multiplexor-test.invalid/'))),
        throwsA(
          isA<PterodactylConnectionException>()
              .having(
                (PterodactylConnectionException error) => error.failure,
                'failure',
                PterodactylConnectionFailure.dns,
              )
              .having(
                (PterodactylConnectionException error) => error.message,
                'message',
                'Cannot resolve multiplexor-test.invalid.',
              ),
        ),
      );
    });

    test('reports how long a silent panel was given', () async {
      final ServerSocket silent = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final List<Socket> held = <Socket>[];
      silent.listen(held.add);
      addTearDown(() async {
        for (final Socket socket in held) {
          socket.destroy();
        }
        await silent.close();
      });
      final DartIoPterodactylTransport transport = DartIoPterodactylTransport(
        timeout: const Duration(seconds: 1),
      );
      addTearDown(transport.close);

      await expectLater(
        transport.send(get(Uri.parse('https://127.0.0.1:${silent.port}/'))),
        throwsA(
          isA<PterodactylConnectionException>()
              .having(
                (PterodactylConnectionException error) => error.failure,
                'failure',
                PterodactylConnectionFailure.timeout,
              )
              .having(
                (PterodactylConnectionException error) => error.message,
                'message',
                contains('did not answer in 1s'),
              ),
        ),
      );
    });

    test('reports a refused connection', () async {
      final ServerSocket probe = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final int port = probe.port;
      await probe.close();
      final DartIoPterodactylTransport transport = DartIoPterodactylTransport();
      addTearDown(transport.close);

      await expectLater(
        transport.send(get(Uri.parse('https://127.0.0.1:$port/'))),
        throwsA(
          isA<PterodactylConnectionException>().having(
            (PterodactylConnectionException error) => error.failure,
            'failure',
            PterodactylConnectionFailure.refused,
          ),
        ),
      );
    });
  });

  group('panel error detail', () {
    test('keeps a sanitized 403 detail and does not call it a bad key', () {
      final _FakeTransport transport = _FakeTransport(<_Reply>[
        _Reply(
          403,
          jsonEncode(<String, Object?>{
            'errors': <Object?>[
              <String, Object?>{
                'code': 'AccessDeniedHttpException',
                'status': '403',
                'detail':
                    'This IP address (203.0.113.9) does not have permission '
                    'to access the API using these credentials.\u001b[31m',
              },
            ],
          }),
        ),
      ]);

      expect(
        () => _client(transport).getAccount(),
        throwsA(
          isA<PterodactylApiException>()
              .having(
                (PterodactylApiException error) => error.isForbidden,
                'isForbidden',
                isTrue,
              )
              .having(
                (PterodactylApiException error) => error.isKeyRejected,
                'isKeyRejected',
                isFalse,
              )
              .having(
                (PterodactylApiException error) => error.detail,
                'detail',
                'This IP address (203.0.113.9) does not have permission to '
                    'access the API using these credentials.',
              )
              .having(
                (PterodactylApiException error) => error.toString(),
                'text',
                allOf(contains('HTTP 403'), contains('203.0.113.9')),
              ),
        ),
      );
    });

    test('drops server-error detail that may echo configuration', () {
      final _FakeTransport transport = _FakeTransport(<_Reply>[
        _Reply(
          500,
          jsonEncode(<String, Object?>{
            'errors': <Object?>[
              <String, Object?>{'detail': 'DB_PASSWORD=do-not-leak'},
            ],
          }),
        ),
      ]);

      expect(
        () => _client(transport).getAccount(),
        throwsA(
          isA<PterodactylApiException>()
              .having(
                (PterodactylApiException error) => error.detail,
                'detail',
                isNull,
              )
              .having(
                (PterodactylApiException error) => error.toString(),
                'text',
                isNot(contains('do-not-leak')),
              ),
        ),
      );
    });
  });

  group('server files', () {
    test('lists a directory and deletes files by root', () async {
      final _FakeTransport transport = _FakeTransport(<_Reply>[
        _Reply(
          200,
          jsonEncode(<String, Object?>{
            'object': 'list',
            'data': <Object?>[
              <String, Object?>{
                'object': 'file_object',
                'attributes': <String, Object?>{
                  'name': 'Iris-3.9.jar',
                  'size': 1024,
                  'is_file': true,
                },
              },
              <String, Object?>{
                'object': 'file_object',
                'attributes': <String, Object?>{
                  'name': 'Iris',
                  'size': 0,
                  'is_file': false,
                },
              },
            ],
          }),
        ),
        const _Reply(204, ''),
      ]);
      final PterodactylClient client = _client(transport);

      final List<PterodactylFileEntry> entries = await client.listFiles(
        'abc123',
        directory: '/plugins',
      );
      await client.deleteFiles(
        'abc123',
        root: '/plugins',
        files: <String>['Iris-3.9.jar'],
      );

      expect(entries.map((PterodactylFileEntry entry) => entry.name), <String>[
        'Iris-3.9.jar',
        'Iris',
      ]);
      expect(entries.first.isFile, isTrue);
      expect(entries.last.isFile, isFalse);
      expect(
        transport.requests.first.uri.path,
        '/control/api/client/servers/abc123/files/list',
      );
      expect(transport.requests.first.uri.queryParameters, <String, String>{
        'directory': '/plugins',
      });
      expect(transport.requests[1].method, 'POST');
      expect(
        transport.requests[1].uri.path,
        '/control/api/client/servers/abc123/files/delete',
      );
      expect(jsonDecode(transport.requests[1].body!), <String, Object?>{
        'root': '/plugins',
        'files': <Object?>['Iris-3.9.jar'],
      });
    });

    test('uploads multipart files to the signed node URL only', () async {
      final _FakeTransport transport = _FakeTransport(<_Reply>[
        _Reply(
          200,
          jsonEncode(<String, Object?>{
            'object': 'signed_url',
            'attributes': <String, Object?>{
              'url': 'https://node.example.test:8080/upload/file?token=jwt',
            },
          }),
        ),
        const _Reply(200, ''),
      ]);
      final PterodactylClient client = _client(transport);

      final Uri signed = await client.getFileUploadUrl('abc123');
      await client.uploadFiles(
        signed,
        directory: '/plugins',
        files: <PterodactylUploadFile>[
          PterodactylUploadFile(
            name: 'Iris-4.0.jar',
            bytes: utf8.encode('jar-bytes'),
          ),
        ],
      );

      final PterodactylTransportRequest upload = transport.requests.last;
      expect(upload.method, 'POST');
      expect(upload.uri.host, 'node.example.test');
      expect(upload.uri.queryParameters, <String, String>{
        'token': 'jwt',
        'directory': '/plugins',
      });
      expect(
        upload.headers.keys,
        isNot(contains(HttpHeaders.authorizationHeader)),
      );
      expect(
        upload.headers[HttpHeaders.contentTypeHeader],
        startsWith('multipart/form-data; boundary='),
      );
      final String body = latin1.decode(upload.bytes!);
      expect(
        body,
        contains(
          'Content-Disposition: form-data; name="files"; '
          'filename="Iris-4.0.jar"',
        ),
      );
      expect(body, contains('jar-bytes'));
    });

    test('refuses a signed upload URL that is not HTTPS', () async {
      final _FakeTransport transport = _FakeTransport(<_Reply>[
        _Reply(
          200,
          jsonEncode(<String, Object?>{
            'object': 'signed_url',
            'attributes': <String, Object?>{
              'url': 'http://node.example.test:8080/upload/file?token=jwt',
            },
          }),
        ),
      ]);

      await expectLater(
        _client(transport).getFileUploadUrl('abc123'),
        throwsA(isA<PterodactylProtocolException>()),
      );
    });

    test('sends non-ASCII file names as UTF-8', () async {
      final _FakeTransport transport = _FakeTransport(<_Reply>[
        const _Reply(200, ''),
      ]);
      final PterodactylClient client = _client(transport);

      await client.uploadFiles(
        Uri.parse('https://node.example.test:8080/upload/file?token=jwt'),
        directory: '/plugins',
        files: <PterodactylUploadFile>[
          PterodactylUploadFile(name: 'Café-ü.jar', bytes: <int>[1]),
          PterodactylUploadFile(name: '名前.jar', bytes: <int>[2]),
        ],
      );

      final String body = utf8.decode(
        transport.requests.single.bytes!,
        allowMalformed: true,
      );
      expect(body, contains('filename="Café-ü.jar"'));
      expect(body, contains('filename="名前.jar"'));
    });

    test('rejects file names that would break the multipart header', () {
      expect(
        () => PterodactylUploadFile(name: 'bad"name.jar', bytes: <int>[1]),
        throwsArgumentError,
      );
      expect(
        () => PterodactylUploadFile(name: '../escape.jar', bytes: <int>[1]),
        throwsArgumentError,
      );
    });
  });
}

PterodactylClient _client(_FakeTransport transport) => PterodactylClient(
  baseUri: Uri.parse('https://panel.example.test/control/'),
  clientKey: 'client-secret',
  applicationKey: 'application-secret',
  transport: transport,
);

String _resourceResponse() => jsonEncode(<String, Object?>{
  'object': 'stats',
  'attributes': <String, Object?>{
    'current_state': 'running',
    'is_suspended': false,
    'resources': <String, Object?>{
      'memory_bytes': 1024,
      'cpu_absolute': 12.5,
      'disk_bytes': 2048,
      'network_rx_bytes': 20,
      'network_tx_bytes': 30,
      'uptime': 4000,
    },
  },
});

String _allocationResponse() => jsonEncode(<String, Object?>{
  'object': 'list',
  'data': <Object?>[
    <String, Object?>{
      'attributes': <String, Object?>{
        'id': 77,
        'ip': '2001:db8::1',
        'alias': null,
        'port': 25565,
        'notes': null,
        'assigned': false,
      },
    },
  ],
  'meta': <String, Object?>{
    'pagination': <String, Object?>{
      'total': 1,
      'count': 1,
      'per_page': 100,
      'current_page': 1,
      'total_pages': 1,
    },
  },
});

Map<String, Object?> _applicationServerAttributes() => <String, Object?>{
  'id': 9,
  'external_id': null,
  'uuid': '00000000-0000-0000-0000-000000000009',
  'identifier': 'server09',
  'name': 'Template',
  'description': '',
  'status': null,
  'user': 5,
  'node': 3,
  'allocation': 77,
  'nest': 1,
  'egg': 2,
  'limits': <String, Object?>{
    'memory': 4096,
    'swap': 0,
    'disk': 10000,
    'io': 500,
    'cpu': 200,
    'threads': null,
    'oom_disabled': false,
  },
  'feature_limits': <String, Object?>{
    'databases': null,
    'allocations': null,
    'backups': null,
  },
  'container': <String, Object?>{
    'image': 'ghcr.io/pterodactyl/yolks:java_21',
    'startup_command': 'java -jar server.jar',
    'environment': <String, Object?>{
      'SERVER_JARFILE': 'server.jar',
      'P_SERVER_ALLOCATION_LIMIT': 2,
    },
    'skip_scripts': false,
  },
};

Map<String, Object?> _clientServerAttributes() => <String, Object?>{
  'identifier': 'abc123',
  'internal_id': 42,
  'uuid': '00000000-0000-0000-0000-000000000042',
  'name': 'Survival',
  'node': 'node-a',
  'description': 'Primary server',
  'server_owner': false,
  'is_node_under_maintenance': false,
  'status': null,
  'sftp_details': <String, Object?>{'ip': 'panel.example.test', 'port': 2022},
  'limits': <String, Object?>{
    'memory': 4096,
    'swap': 0,
    'disk': 12000,
    'io': 500,
    'cpu': 200,
    'threads': null,
    'oom_disabled': false,
  },
  'feature_limits': <String, Object?>{
    'databases': 2,
    'allocations': 2,
    'backups': 3,
  },
  'relationships': <String, Object?>{
    'allocations': <String, Object?>{'data': <Object?>[]},
    'variables': <String, Object?>{'data': <Object?>[]},
  },
};

Map<String, Object?> _startupVariableAttributes() => <String, Object?>{
  'name': 'Server Jar File',
  'description': 'Jar launched by the server',
  'env_variable': 'SERVER_JARFILE',
  'default_value': 'server.jar',
  'server_value': 'paper.jar',
  'is_editable': true,
  'rules': 'required|string|max:64',
};

Map<String, Object?> _sshKeyAttributes(String publicKey) => <String, Object?>{
  'name': 'Multiplexor SMB',
  'fingerprint': 'SHA256:fixture',
  'public_key': publicKey,
  'created_at': '2026-08-12T12:00:00+00:00',
};

const String _ed25519PublicKey =
    'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOaXIq09NH4a93EVdrvHYiZ67Wj+'
    'GBEBQ9ou4W0qSYm2 multiplexor@test';

final class _Reply {
  const _Reply(this.statusCode, this.body);
  final int statusCode;
  final String body;
}

final class _FakeTransport implements PterodactylTransport {
  _FakeTransport(this._replies);
  final List<_Reply> _replies;
  final List<PterodactylTransportRequest> requests =
      <PterodactylTransportRequest>[];

  @override
  Future<PterodactylTransportResponse> send(
    PterodactylTransportRequest request,
  ) async {
    requests.add(request);
    final _Reply reply = _replies.removeAt(0);
    return PterodactylTransportResponse(
      statusCode: reply.statusCode,
      body: reply.body,
    );
  }

  @override
  void close() {}
}
