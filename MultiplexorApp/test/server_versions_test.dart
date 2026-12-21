import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/models/build_cache.dart';
import 'package:multiplexor/models/build_version_catalog.dart';
import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/native_command_service.dart';
import 'package:test/test.dart';

void main() {
  test(
    'an upstream build change overrides a fresh jar only for that game version',
    () {
      final catalog = BuildVersionCatalog(
        type: 'folia',
        supported: const ['26.2', '26.3'],
        latest: '26.3',
        latestJar: 'folia-26.3-31.jar',
        cache: const [
          BuildCacheEntry(
            type: 'folia',
            jarName: 'folia-26.3-21.jar',
            age: Duration(days: 2),
          ),
          BuildCacheEntry(
            type: 'folia',
            jarName: 'folia-26.3-26.jar',
            age: Duration(minutes: 10),
          ),
          BuildCacheEntry(
            type: 'folia',
            jarName: 'folia-26.2-200.jar',
            age: Duration.zero,
          ),
        ],
      );
      expect(catalog.cachedLabel, '26.3 #26');
      expect(catalog.latestLabel, '26.3 #31');
      expect(catalog.needsNewBuild('26.3'), isTrue);
      expect(catalog.needsNewBuild('26.2'), isFalse);
      expect(catalog.latestCached, isFalse);
    },
  );

  for (final (type, mc, jar, label) in [
    ('paper', '26.4', 'paper-26.4-70.jar', '#70'),
    ('purpur', '26.4', 'purpur-26.4-2665.jar', '#2665'),
    ('spigot', '26.3', 'spigot-26.3-4665.jar', '#4665'),
    ('leaf', '26.3', 'leaf-26.3-39.jar', '#39'),
    ('canvas', '26.4', 'canvas-26.4-1065.jar', '#1065'),
    ('mohist', '1.20.2', 'mohist-1.20.2-174.jar', '#174'),
    (
      'fabric',
      '26.4',
      'fabric-26.4-loader.0.20.1-installer.1.1.2.jar',
      '0.20.1',
    ),
    ('forge', '26.4', 'forge-26.4-67.0.6-installer.jar', '67.0.6'),
    (
      'neoforge',
      '26.4',
      'neoforge-26.4.0.34-beta-installer.jar',
      '26.4.0.34-beta',
    ),
  ]) {
    test('$type compares the provider artifact with the local cache', () {
      final catalog = BuildVersionCatalog(
        type: type,
        supported: [mc],
        latest: mc,
        latestJar: jar,
        cache: [BuildCacheEntry(type: type, jarName: jar, age: Duration.zero)],
      );
      expect(catalog.latestBuild, label);
      expect(catalog.latestLabel, '$mc $label');
      expect(catalog.cachedLabel, catalog.latestLabel);
      expect(catalog.latestCached, isTrue);
      expect(catalog.needsNewBuild(mc), isFalse);
    });
  }

  test(
    'an unnumbered cache file cannot prove the upstream build is current',
    () {
      final catalog = BuildVersionCatalog(
        type: 'leaf',
        latest: '26.3',
        supported: const ['26.3'],
        latestJar: 'leaf-26.3-mojmap.jar',
        cache: const [
          BuildCacheEntry(
            type: 'leaf',
            jarName: 'leaf-26.3-mojmap.jar',
            age: Duration.zero,
          ),
        ],
      );
      expect(catalog.latestCached, isFalse);
      expect(catalog.latestLabel, '26.3');
      expect(catalog.needsNewBuild('26.3'), isFalse);
    },
  );

  group('publisher metadata', () {
    late List<String> requests;
    setUp(() => requests = []);

    Future<BuildVersionCatalog> check(
      String type,
      Map<String, Object> replies, {
      ConsumerProfile profile = ConsumerProfile.plugin,
    }) {
      final context = ManagerContext(
        rootDir: ManagerContext.detectRoot(),
        verbose: false,
        requestedConsumer: profile,
      );
      final source = NativeCommandService(
        context: context,
        consumerService: ConsumerService(context),
      );
      addTearDown(source.disposeRcon);
      return HttpOverrides.runZoned(
        () => source.serverVersions(type),
        createHttpClient: (_) => _Client((url) {
          requests.add(url.path);
          return replies[url.path];
        }),
      );
    }

    test(
      'a missing Folia release falls back to a downloadable build and stable history',
      () async {
        Map<String, Object> build(int id, String channel) => {
          'id': id,
          'channel': channel,
          'downloads': {
            'server:default': {'url': 'https://example.invalid/$id.jar'},
          },
        };
        final catalog = await check('folia', {
          '/v3/projects/folia': {
            'versions': {
              '26': ['26.4', '26.3', '26.4-pre1', '26.2'],
            },
          },
          '/v3/projects/folia/versions/26.4/builds': [],
          '/v3/projects/folia/versions/26.3/builds': [
            build(29, 'STABLE'),
            build(32, 'EXPERIMENTAL'),
            build(31, 'STABLE'),
            build(31, 'STABLE'),
            {'id': 40, 'channel': 'STABLE', 'downloads': {}},
          ],
        });
        expect(catalog.latestLabel, '26.3 #31');
        expect(catalog.supported, ['26.2', '26.3']);
        expect(catalog.recentBuilds, ['#31', '#29']);
        expect(requests, hasLength(3));
        expect(requests.any((path) => path.endsWith('.jar')), isFalse);
      },
    );

    test(
      'no metadata stays unavailable and never reports a generic game release',
      () async {
        final catalog = await check('paper', {});
        expect(catalog.latest, isNull);
        expect(catalog.latestCached, isFalse);
        expect(catalog.metadataUnavailable, isTrue);
        expect(catalog.needsNewBuild('26.3'), isFalse);
        expect(requests, ['/v3/projects/paper']);
      },
    );

    test(
      'Spigot discovery reads the manifest without starting BuildTools',
      () async {
        final catalog = await check('spigot', {
          '/versions/': '<a href="26.4.json">26.4</a>',
          '/versions/26.4.json': {'name': '4678'},
        });
        expect(catalog.latestLabel, '26.4 #4678');
        expect(requests, ['/versions/', '/versions/26.4.json']);
      },
    );

    test(
      'Forge history starts at the promoted build and ignores other releases',
      () async {
        final catalog = await check('forge', {
          '/net/minecraftforge/forge/promotions_slim.json': {
            'promos': {'26.4-latest': '67.0.6', '26.4-recommended': '67.0.1'},
          },
          '/net/minecraftforge/forge/maven-metadata.xml':
              '<version>26.4-67.0.7</version><version>26.4-67.0.6</version>'
              '<version>26.4-67.0.5</version><version>26.3-66.0.2</version>',
        }, profile: ConsumerProfile.forge);
        expect(catalog.latestLabel, '26.4 67.0.6');
        expect(catalog.recentBuilds, ['67.0.6', '67.0.5']);
        expect(requests, hasLength(2));
      },
    );

    test('NeoForge release and loader builds use one manifest', () async {
      final catalog = await check('neoforge', {
        '/releases/net/neoforged/neoforge/maven-metadata.xml':
            '<version>26.4.0.34-beta</version><version>26.4.0.8-beta</version>'
            '<version>26.3.0.99</version>',
      }, profile: ConsumerProfile.neoforge);
      expect(catalog.supported, ['26.3', '26.4']);
      expect(catalog.latestLabel, '26.4 26.4.0.34-beta');
      expect(catalog.recentBuilds, ['26.4.0.34-beta', '26.4.0.8-beta']);
      expect(requests, hasLength(1));
    });
  });
}

// Route the native provider's GETs to in-memory fixtures. No sockets or
// temporary server workspace are required.
class _Client implements HttpClient {
  _Client(this.read);
  final Object? Function(Uri) read;
  @override
  Duration? connectionTimeout;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async => _Request(read(url));
  @override
  void close({bool force = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Request implements HttpClientRequest {
  _Request(this.data);
  final Object? data;
  @override
  HttpHeaders get headers => _Headers();
  @override
  Future<HttpClientResponse> close() async => _Response(data);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Headers implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Response extends StreamView<List<int>> implements HttpClientResponse {
  _Response(Object? data)
    : statusCode = data == null ? 503 : 200,
      super(
        Stream.value(utf8.encode(data is String ? data : jsonEncode(data))),
      );
  @override
  final int statusCode;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
