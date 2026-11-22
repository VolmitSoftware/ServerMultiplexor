import 'dart:async';
import 'dart:io';

import 'package:multiplexor/services/pterodactyl/pterodactyl_credential.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_credential_store.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_profile.dart';
import 'package:test/test.dart';

void main() {
  final PterodactylProfile profile = PterodactylProfile(
    id: 'dev',
    name: 'Development',
    panelUri: Uri.parse('https://dev.volmitsoftware.com'),
  );

  test('uses the stable origin-bound Keychain identity', () {
    expect(
      PterodactylCredentialStore.keychainService,
      'com.volmit.multiplexor.pterodactyl',
    );
    expect(
      PterodactylCredentialStore.keychainAccountFor(
        profile,
        PterodactylCredentialRole.client,
      ),
      'v1:dev:client:https://dev.volmitsoftware.com',
    );
  });

  test('redacts credentials and rejects whitespace injection', () {
    const String token = 'ptlc_super_secret';
    final PterodactylCredential credential = PterodactylCredential(token);

    expect(credential.toString(), isNot(contains(token)));
    expect(
      () => PterodactylCredential('$token\nHeader: bad'),
      throwsFormatException,
    );
  });

  test('infers standard client and application key prefixes', () {
    expect(
      inferPterodactylCredentialRole('ptlc_client_value'),
      PterodactylCredentialRole.client,
    );
    expect(
      inferPterodactylCredentialRole('PTLA_application_value'),
      PterodactylCredentialRole.application,
    );
    expect(inferPterodactylCredentialRole('legacy-compatible-key'), isNull);
  });

  test('caches a validated environment credential for the session', () async {
    final String credentialVariable =
        PterodactylCredentialStore.environmentVariableFor(
          profile,
          PterodactylCredentialRole.client,
        );
    final String originVariable =
        PterodactylCredentialStore.environmentOriginVariableFor(profile);
    final Map<String, String> environment = <String, String>{
      credentialVariable: 'ptlc_environment',
      originVariable: profile.origin,
    };
    final PterodactylCredentialStore store = PterodactylCredentialStore(
      '/unused/.multiplexor',
      environment: environment,
    );

    expect(
      (await store.read(profile, PterodactylCredentialRole.client))?.value,
      'ptlc_environment',
    );
    environment.clear();
    expect(
      (await store.read(profile, PterodactylCredentialRole.client))?.value,
      'ptlc_environment',
    );
  });

  test('session credentials take precedence over environment', () async {
    final String credentialVariable =
        PterodactylCredentialStore.environmentVariableFor(
          profile,
          PterodactylCredentialRole.client,
        );
    final String originVariable =
        PterodactylCredentialStore.environmentOriginVariableFor(profile);
    final PterodactylCredentialStore store = PterodactylCredentialStore(
      '/unused/.multiplexor',
      environment: <String, String>{
        credentialVariable: 'ptlc_environment',
        originVariable: profile.origin,
      },
    );
    store.putForSession(
      profile,
      PterodactylCredentialRole.client,
      PterodactylCredential('ptlc_session'),
    );

    expect(
      (await store.read(profile, PterodactylCredentialRole.client))?.value,
      'ptlc_session',
    );
  });

  test('environment IDs distinguish hyphens from underscores', () {
    final PterodactylProfile hyphenated = PterodactylProfile(
      id: 'panel-east',
      name: 'East',
      panelUri: Uri.parse('https://east.example.com'),
    );
    final PterodactylProfile underscored = PterodactylProfile(
      id: 'panel_east',
      name: 'East alternate',
      panelUri: Uri.parse('https://alternate.example.com'),
    );

    expect(
      PterodactylCredentialStore.environmentVariableFor(
        hyphenated,
        PterodactylCredentialRole.client,
      ),
      'MULTIPLEXOR_PTERODACTYL_PANEL_2DEAST_CLIENT_API_KEY',
    );
    expect(
      PterodactylCredentialStore.environmentVariableFor(
        underscored,
        PterodactylCredentialRole.client,
      ),
      'MULTIPLEXOR_PTERODACTYL_PANEL_5FEAST_CLIENT_API_KEY',
    );
  });

  test('rejects an environment credential without its exact origin', () async {
    final String credentialVariable =
        PterodactylCredentialStore.environmentVariableFor(
          profile,
          PterodactylCredentialRole.client,
        );
    final String originVariable =
        PterodactylCredentialStore.environmentOriginVariableFor(profile);

    for (final Map<String, String> environment in <Map<String, String>>[
      <String, String>{credentialVariable: 'ptlc_environment'},
      <String, String>{
        credentialVariable: 'ptlc_environment',
        originVariable: 'https://other.example.com',
      },
    ]) {
      final PterodactylCredentialStore store = PterodactylCredentialStore(
        '/unused/.multiplexor',
        environment: environment,
      );
      await expectLater(
        store.read(profile, PterodactylCredentialRole.client),
        throwsA(
          isA<StateError>().having(
            (StateError error) => error.toString(),
            'message',
            allOf(
              contains(originVariable),
              isNot(contains('ptlc_environment')),
            ),
          ),
        ),
      );
    }
  });

  test('caches a successful Keychain read for the session', () async {
    final Directory temporary = Directory.systemTemp.createTempSync(
      'multiplexor-keychain-test-',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    final File executable = File('${temporary.path}/security-stub')
      ..writeAsStringSync('''#!/bin/sh
printf x >> "\$0.count"
printf ptlc_keychain
''');
    final ProcessResult chmod = Process.runSync('chmod', <String>[
      '700',
      executable.path,
    ]);
    expect(chmod.exitCode, 0);
    final PterodactylCredentialStore store = PterodactylCredentialStore(
      '/unused/.multiplexor',
      environment: const <String, String>{},
      securityExecutable: executable.path,
    );

    expect(
      (await store.read(profile, PterodactylCredentialRole.client))?.value,
      'ptlc_keychain',
    );
    expect(
      (await store.read(profile, PterodactylCredentialRole.client))?.value,
      'ptlc_keychain',
    );
    expect(File('${executable.path}.count').readAsStringSync(), 'x');
  }, skip: !Platform.isMacOS);

  group('Keychain save', () {
    late Directory temporary;
    late File executable;

    // Records every invocation; `-i` reads its command from stdin and
    // find-generic-password answers with the contents of `<stub>.value`.
    setUp(() {
      temporary = Directory.systemTemp.createTempSync(
        'multiplexor-keychain-save-test-',
      );
      executable = File('${temporary.path}/security-stub')
        ..writeAsStringSync('''#!/bin/sh
printf '%s\\n' "\$*" >> "\$0.args"
case "\$1" in
  -i) cat >> "\$0.stdin" ;;
  find-generic-password) cat "\$0.value" 2>/dev/null || exit 44 ;;
  delete-generic-password) exit 44 ;;
esac
''');
      final ProcessResult chmod = Process.runSync('chmod', <String>[
        '700',
        executable.path,
      ]);
      expect(chmod.exitCode, 0);
    });
    tearDown(() => temporary.deleteSync(recursive: true));

    PterodactylCredentialStore stubStore({
      Duration keychainTimeout = const Duration(seconds: 30),
    }) => PterodactylCredentialStore(
      '/unused/.multiplexor',
      environment: const <String, String>{},
      securityExecutable: executable.path,
      keychainTimeout: keychainTimeout,
    );

    String hex(String value) => value.codeUnits
        .map((int unit) => unit.toRadixString(16).padLeft(2, '0'))
        .join();

    test('drives security -i over stdin with the secret only as hex', () async {
      const String value = 'ptlc_restore_only_on_stdin';
      File('${executable.path}.value').writeAsStringSync('$value\n');
      final PterodactylCredentialStore store = stubStore();

      await store.restore(
        profile,
        PterodactylCredentialRole.client,
        PterodactylCredential(value),
      );

      final String args = File('${executable.path}.args').readAsStringSync();
      final String command = File(
        '${executable.path}.stdin',
      ).readAsStringSync();
      expect(args.split('\n'), contains('-i'));
      expect(args, isNot(contains(value)));
      expect(args, isNot(contains(hex(value))));
      expect(command, startsWith('add-generic-password '));
      expect(
        command,
        contains('-a "v1:dev:client:https://dev.volmitsoftware.com"'),
      );
      expect(command, contains('-X ${hex(value)}'));
      expect(command, isNot(contains(value)));
      expect(command, isNot(contains(' -U')));
      expect(
        command.split('\n').where((String line) => line.isNotEmpty),
        hasLength(1),
      );
      expect(
        (await store.read(profile, PterodactylCredentialRole.client))?.value,
        value,
      );
    }, skip: !Platform.isMacOS);

    test('rejects a read-back that differs from the saved value', () async {
      const String value = 'ptlc_expected_value';
      File(
        '${executable.path}.value',
      ).writeAsStringSync('password data for new item:\n');
      final PterodactylCredentialStore store = stubStore();

      await expectLater(
        store.save(
          profile,
          PterodactylCredentialRole.client,
          PterodactylCredential(value),
        ),
        throwsA(
          isA<StateError>().having(
            (StateError error) => error.message,
            'message',
            isNot(contains(value)),
          ),
        ),
      );
      // A rejected save must not be served from the session cache.
      File('${executable.path}.value').deleteSync();
      expect(
        await store.read(profile, PterodactylCredentialRole.client),
        isNull,
      );
    }, skip: !Platform.isMacOS);

    test('kills a security process that does not answer', () async {
      executable.writeAsStringSync('''#!/bin/sh
printf '%s' "\$\$" > "\$0.pid"
exec sleep 30
''');
      final PterodactylCredentialStore store = stubStore(
        keychainTimeout: const Duration(milliseconds: 300),
      );

      await expectLater(
        store.save(
          profile,
          PterodactylCredentialRole.client,
          PterodactylCredential('ptlc_timeout'),
        ),
        throwsA(
          isA<StateError>().having(
            (StateError error) => error.message,
            'message',
            contains('Keychain did not answer'),
          ),
        ),
      );
      final String pid = File('${executable.path}.pid').readAsStringSync();
      final ProcessResult alive = Process.runSync('kill', <String>['-0', pid]);
      expect(alive.exitCode, isNot(0));
    }, skip: !Platform.isMacOS);
  });

  group('Keychain replacement rollback', () {
    late Directory temporary;
    late File executable;

    // One file per role stands in for the Keychain item; `<stub>.fail-<role>`
    // makes the next add for that role fail once.
    setUp(() {
      temporary = Directory.systemTemp.createTempSync(
        'multiplexor-keychain-rollback-test-',
      );
      executable = File('${temporary.path}/security-stub')
        ..writeAsStringSync(r'''#!/bin/sh
role() { printf '%s' "$1" | cut -d: -f3; }
case "$1" in
  find-generic-password) cat "$0.$(role "$3")" 2>/dev/null || exit 44 ;;
  delete-generic-password)
    r=$(role "$3"); [ -f "$0.$r" ] || exit 44; rm "$0.$r" ;;
  -i)
    line=$(cat)
    r=$(role "$(printf '%s' "$line" | sed -n 's/.*-a "\([^"]*\)".*/\1/p')")
    [ -f "$0.fail-$r" ] && { rm "$0.fail-$r"; exit 1; }
    printf '%s' "$line" | sed -n 's/.*-X \([0-9a-f]*\).*/\1/p' | xxd -r -p > "$0.$r"
    printf '\n' >> "$0.$r" ;;
esac
''');
      final ProcessResult chmod = Process.runSync('chmod', <String>[
        '700',
        executable.path,
      ]);
      expect(chmod.exitCode, 0);
    });
    tearDown(() => temporary.deleteSync(recursive: true));

    PterodactylCredentialStore stubStore() => PterodactylCredentialStore(
      '/unused/.multiplexor',
      environment: const <String, String>{},
      securityExecutable: executable.path,
    );

    Future<String?> stored(PterodactylCredentialRole role) async =>
        (await stubStore().read(profile, role))?.value;

    test('a failed add keeps the key that worked', () async {
      File('${executable.path}.client').writeAsStringSync('ptlc_working\n');
      File('${executable.path}.fail-client').writeAsStringSync('');
      final PterodactylCredentialStore store = stubStore();

      await expectLater(
        store.save(
          profile,
          PterodactylCredentialRole.client,
          PterodactylCredential('ptlc_replacement'),
        ),
        throwsStateError,
      );

      expect(await stored(PterodactylCredentialRole.client), 'ptlc_working');
      expect(
        (await store.read(profile, PterodactylCredentialRole.client))?.value,
        'ptlc_working',
      );
    }, skip: !Platform.isMacOS);

    test('both keys are saved or neither is', () async {
      File('${executable.path}.client').writeAsStringSync('ptlc_working\n');
      File('${executable.path}.fail-application').writeAsStringSync('');
      final PterodactylCredentialStore store = stubStore();

      await expectLater(
        store.saveAll(
          profile,
          <PterodactylCredentialRole, PterodactylCredential>{
            PterodactylCredentialRole.client: PterodactylCredential(
              'ptlc_replacement',
            ),
            PterodactylCredentialRole.application: PterodactylCredential(
              'ptla_replacement',
            ),
          },
        ),
        throwsStateError,
      );

      expect(await stored(PterodactylCredentialRole.client), 'ptlc_working');
      expect(await stored(PterodactylCredentialRole.application), isNull);
      expect(
        (await store.read(profile, PterodactylCredentialRole.client))?.value,
        'ptlc_working',
      );
    }, skip: !Platform.isMacOS);
  });

  group('Keychain integration', () {
    late Directory temporary;
    late String keychain;
    bool keychainAnswered = false;

    // Bounded and asynchronous: a wedged securityd must skip this test, not
    // block the isolate the way a synchronous run would.
    Future<int?> security(List<String> arguments) async {
      final Process process = await Process.start(
        '/usr/bin/security',
        arguments,
      );
      final Future<List<void>> drained = Future.wait<void>(<Future<void>>[
        process.stdout.drain<void>(),
        process.stderr.drain<void>(),
      ]);
      try {
        final int code = await process.exitCode.timeout(
          const Duration(seconds: 10),
        );
        await drained;
        return code;
      } on TimeoutException {
        process.kill(ProcessSignal.sigkill);
        return null;
      }
    }

    setUp(() async {
      temporary = Directory.systemTemp.createTempSync(
        'multiplexor-keychain-integration-',
      );
      keychain = '${temporary.path}/throwaway.keychain-db';
      keychainAnswered = false;
      for (final List<String> arguments in <List<String>>[
        <String>['create-keychain', '-p', 'test', keychain],
        <String>['unlock-keychain', '-p', 'test', keychain],
      ]) {
        final int? code = await security(arguments);
        if (code == null) return;
        expect(code, 0, reason: 'security ${arguments.first}');
      }
      keychainAnswered = true;
    });
    tearDown(() async {
      if (File(keychain).existsSync()) {
        await security(<String>['delete-keychain', keychain]);
      }
      temporary.deleteSync(recursive: true);
    });

    PterodactylCredentialStore keychainStore() => PterodactylCredentialStore(
      '/unused/.multiplexor',
      environment: const <String, String>{},
      keychainPath: keychain,
    );

    Future<String?> stored() async => (await keychainStore().read(
      profile,
      PterodactylCredentialRole.client,
    ))?.value;

    test('save, replace, restore, and remove round-trip', () async {
      if (!keychainAnswered) {
        markTestSkipped('Keychain services did not answer within 10 s.');
        return;
      }
      const String first = r'ptlc_first"quote\slash';
      const String second = 'ptlc_second_value';

      await keychainStore().save(
        profile,
        PterodactylCredentialRole.client,
        PterodactylCredential(first),
      );
      expect(await stored(), first);

      await keychainStore().save(
        profile,
        PterodactylCredentialRole.client,
        PterodactylCredential(second),
      );
      expect(await stored(), second);

      await keychainStore().restore(
        profile,
        PterodactylCredentialRole.client,
        PterodactylCredential(first),
      );
      expect(await stored(), first);

      await keychainStore().remove(profile, PterodactylCredentialRole.client);
      expect(await stored(), isNull);
    }, skip: !Platform.isMacOS);
  });
}
