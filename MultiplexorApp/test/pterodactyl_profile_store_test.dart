import 'dart:io';

import 'package:multiplexor/services/pterodactyl/pterodactyl_profile.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_profile_store.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('normalizes an HTTPS origin and rejects unsafe URLs', () {
    final PterodactylProfile profile = PterodactylProfile(
      id: ' DEV ',
      name: 'Development',
      panelUri: Uri.parse('https://dev.volmitsoftware.com:443/'),
    );

    expect(profile.id, 'dev');
    expect(profile.origin, 'https://dev.volmitsoftware.com');
    expect(
      () => PterodactylProfile(
        id: 'bad',
        name: 'Bad',
        panelUri: Uri.parse('http://example.test'),
      ),
      throwsFormatException,
    );
  });

  test('round-trips only non-secret profile fields', () {
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-profile-store-',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    final String metadataPath = p.join(temporary.path, '.multiplexor');
    final PterodactylProfileStore store = PterodactylProfileStore(metadataPath);
    final PterodactylProfile profile = PterodactylProfile(
      id: 'dev',
      name: 'Development',
      panelUri: Uri.parse('https://dev.volmitsoftware.com'),
    );

    store.save(profile);

    expect(store.load('dev'), profile);
    expect(store.loadActiveId(), 'dev');
    final String document = File(
      p.join(metadataPath, 'pterodactyl-profiles.yaml'),
    ).readAsStringSync();
    expect(document, isNot(contains('credential')));
    expect(document, isNot(contains('api_key')));
  });

  test('persists the selected account and advances it after removal', () {
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-profile-active-',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    final PterodactylProfileStore store = PterodactylProfileStore(
      temporary.path,
    );
    final PterodactylProfile alpha = PterodactylProfile(
      id: 'alpha',
      name: 'Alpha',
      panelUri: Uri.parse('https://alpha.example.test'),
    );
    final PterodactylProfile beta = PterodactylProfile(
      id: 'beta',
      name: 'Beta',
      panelUri: Uri.parse('https://beta.example.test'),
    );

    store
      ..save(alpha)
      ..save(beta)
      ..setActive('beta');

    expect(store.loadActiveId(), 'beta');
    expect(store.remove('beta'), isTrue);
    expect(store.loadActiveId(), 'alpha');
  });

  test('loads schema v1 profiles with the first account selected', () {
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-profile-legacy-',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    final File file = File(p.join(temporary.path, 'profiles.yaml'))
      ..writeAsStringSync('''
schema_version: 1
profiles:
  - id: beta
    name: Beta
    panel_url: https://beta.example.test
  - id: alpha
    name: Alpha
    panel_url: https://alpha.example.test
''');
    final PterodactylProfileStore store = PterodactylProfileStore.atFile(file);

    expect(store.loadAll().map((PterodactylProfile item) => item.id), <String>[
      'alpha',
      'beta',
    ]);
    expect(store.loadActiveId(), 'alpha');
  });

  test('rejects a selected account that does not exist', () {
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-profile-invalid-active-',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    final File file = File(p.join(temporary.path, 'profiles.yaml'))
      ..writeAsStringSync('''
schema_version: 2
active_profile: missing
profiles:
  - id: dev
    name: Development
    panel_url: https://dev.example.test
''');

    expect(
      () => PterodactylProfileStore.atFile(file).loadAll(),
      throwsFormatException,
    );
  });

  test('rejects unknown fields rather than accepting token-shaped data', () {
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-profile-store-',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    final File file = File(p.join(temporary.path, 'profiles.yaml'))
      ..writeAsStringSync('''
schema_version: 1
profiles:
  - id: dev
    name: Development
    panel_url: https://dev.volmitsoftware.com
    api_key: must-not-be-loaded
''');

    expect(
      () => PterodactylProfileStore.atFile(file).loadAll(),
      throwsFormatException,
    );
  });

  group('panel address input', () {
    test('adds https and keeps only the origin', () {
      final PterodactylPanelAddress address = PterodactylPanelAddress.parse(
        '  Panel.Example.com:8443/admin/  ',
      );

      expect(address.origin, Uri.parse('https://panel.example.com:8443'));
      expect(address.serverIdentifier, isNull);
    });

    test('strips trailing slashes, queries, and credentials', () {
      expect(
        PterodactylPanelAddress.parse(
          'https://user:pw@panel.example.com///?x=1#top',
        ).origin,
        Uri.parse('https://panel.example.com'),
      );
    });

    test('keeps the server id from a pasted server link', () {
      final PterodactylPanelAddress address = PterodactylPanelAddress.parse(
        'https://panel.example.com/server/1a2b3c4d/files',
      );

      expect(address.origin, Uri.parse('https://panel.example.com'));
      expect(address.serverIdentifier, '1a2b3c4d');
    });

    test('explains why plain http is refused', () {
      expect(
        () => PterodactylPanelAddress.parse('http://panel.example.com'),
        throwsA(
          isA<FormatException>().having(
            (FormatException error) => error.message,
            'message',
            allOf(contains('https://'), contains('API key')),
          ),
        ),
      );
    });

    test('rejects empty and host-less input', () {
      expect(() => PterodactylPanelAddress.parse('  '), throwsFormatException);
      expect(
        () => PterodactylPanelAddress.parse('https:///server/x'),
        throwsFormatException,
      );
      expect(
        () => PterodactylPanelAddress.parse('ftp://panel.example.com'),
        throwsFormatException,
      );
    });
  });

  group('connection ids from the panel host', () {
    test('slugs the host into a valid id', () {
      expect(
        PterodactylProfile.suggestId(
          Uri.parse('https://Panel.Example.com:8443'),
          const <String>[],
        ),
        'panel-example-com',
      );
    });

    test('adds a numeric suffix when the id is taken', () {
      expect(
        PterodactylProfile.suggestId(
          Uri.parse('https://panel.example.com'),
          const <String>['panel-example-com', 'panel-example-com-2'],
        ),
        'panel-example-com-3',
      );
    });

    test('stays within the id length limit', () {
      final String id = PterodactylProfile.suggestId(
        Uri.parse('https://${'a' * 70}.example.com'),
        const <String>[],
      );

      expect(id.length, lessThanOrEqualTo(64));
      expect(PterodactylProfile.isValidId(id), isTrue);
    });
  });

  group('profile for a connect request', () {
    final String panelCa = p.join(Directory.systemTemp.path, 'panel-ca.pem');
    final PterodactylProfile existing = PterodactylProfile(
      id: 'remote',
      name: 'Production',
      panelUri: Uri.parse('https://panel.example.com'),
      trustedCertificatePath: panelCa,
    );

    test('reuses the profile already pointing at the same panel', () {
      final PterodactylProfile profile = PterodactylProfile.forConnect(
        existing: <PterodactylProfile>[existing],
        origin: Uri.parse('https://panel.example.com'),
      );

      expect(profile.id, 'remote');
      expect(profile.name, 'Production');
      expect(profile.trustedCertificatePath, panelCa);
    });

    test('keeps name and certificate when only the URL changes', () {
      final PterodactylProfile profile = PterodactylProfile.forConnect(
        existing: <PterodactylProfile>[existing],
        origin: Uri.parse('https://new-panel.example.com'),
        id: 'remote',
      );

      expect(profile.origin, 'https://new-panel.example.com');
      expect(profile.name, 'Production');
      expect(profile.trustedCertificatePath, panelCa);
    });

    test('derives id and name from a new host', () {
      final PterodactylProfile profile = PterodactylProfile.forConnect(
        existing: <PterodactylProfile>[existing],
        origin: Uri.parse('https://games.example.org:8443'),
      );

      expect(profile.id, 'games-example-org');
      expect(profile.name, 'games.example.org');
      expect(profile.trustedCertificatePath, isNull);
    });

    test('a dropped certificate is not carried over', () {
      final PterodactylProfile profile = PterodactylProfile.forConnect(
        existing: <PterodactylProfile>[existing],
        origin: Uri.parse('https://panel.example.com'),
        keepTrustedCertificate: false,
      );

      expect(profile.id, 'remote');
      expect(profile.trustedCertificatePath, isNull);
    });

    test('explicit name and certificate win', () {
      final String otherCa = p.join(Directory.systemTemp.path, 'other-ca.pem');
      final PterodactylProfile profile = PterodactylProfile.forConnect(
        existing: <PterodactylProfile>[existing],
        origin: Uri.parse('https://panel.example.com'),
        name: 'Renamed',
        trustedCertificatePath: otherCa,
      );

      expect(profile.name, 'Renamed');
      expect(profile.trustedCertificatePath, otherCa);
    });
  });
}
