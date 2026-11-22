import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'pterodactyl_credential.dart';
import 'pterodactyl_profile.dart';

/// Resolves credentials from session memory, environment, then macOS Keychain.
///
/// The secret is never placed in argv, configuration, or Multiplexor output.
final class PterodactylCredentialStore {
  PterodactylCredentialStore(
    this.metadataDirectoryPath, {
    Map<String, String>? environment,
    this.securityExecutable = '/usr/bin/security',
    this.keychainPath,
    this.keychainTimeout = const Duration(seconds: 30),
  }) : _environment = environment ?? Platform.environment;

  static const String keychainService = 'com.volmit.multiplexor.pterodactyl';

  final String metadataDirectoryPath;
  final String securityExecutable;

  /// Explicit keychain file for every `security` call; null uses the user's
  /// default keychain.
  final String? keychainPath;

  /// Upper bound for one save step; long enough to answer an unlock prompt.
  final Duration keychainTimeout;
  final Map<String, String> _environment;
  final Map<String, PterodactylCredential> _session =
      <String, PterodactylCredential>{};

  static String keychainAccountFor(
    PterodactylProfile profile,
    PterodactylCredentialRole role,
  ) => 'v1:${profile.id}:${role.key}:${profile.origin}';

  static String environmentVariableFor(
    PterodactylProfile profile,
    PterodactylCredentialRole role,
  ) {
    final String id = _environmentId(profile.id);
    final String suffix = switch (role) {
      PterodactylCredentialRole.client => 'CLIENT_API_KEY',
      PterodactylCredentialRole.application => 'APPLICATION_API_KEY',
    };
    return 'MULTIPLEXOR_PTERODACTYL_${id}_$suffix';
  }

  static String environmentOriginVariableFor(PterodactylProfile profile) =>
      'MULTIPLEXOR_PTERODACTYL_${_environmentId(profile.id)}_ORIGIN';

  void putForSession(
    PterodactylProfile profile,
    PterodactylCredentialRole role,
    PterodactylCredential credential,
  ) {
    _session[keychainAccountFor(profile, role)] = credential;
  }

  /// Drops the in-memory value only; the next read falls back to Keychain.
  void forgetForSession(
    PterodactylProfile profile,
    PterodactylCredentialRole role,
  ) {
    _session.remove(keychainAccountFor(profile, role));
  }

  Future<PterodactylCredential?> read(
    PterodactylProfile profile,
    PterodactylCredentialRole role,
  ) async {
    final String account = keychainAccountFor(profile, role);
    final PterodactylCredential? session = _session[account];
    if (session != null) return session;

    final String? environmentValue =
        _environment[environmentVariableFor(profile, role)];
    if (environmentValue != null) {
      final String originVariable = environmentOriginVariableFor(profile);
      if (_environment[originVariable] != profile.origin) {
        throw StateError(
          '$originVariable must exactly match the configured panel origin.',
        );
      }
      final PterodactylCredential credential = PterodactylCredential(
        environmentValue,
      );
      _session[account] = credential;
      return credential;
    }
    if (!Platform.isMacOS) return null;

    final String? value = await _findPassword(account);
    if (value == null) return null;
    final PterodactylCredential credential = PterodactylCredential(value);
    _session[account] = credential;
    return credential;
  }

  Future<bool> contains(
    PterodactylProfile profile,
    PterodactylCredentialRole role,
  ) async => await read(profile, role) != null;

  /// Persists a validated credential supplied through masked input.
  Future<void> save(
    PterodactylProfile profile,
    PterodactylCredentialRole role,
    PterodactylCredential credential,
  ) => saveAll(profile, <PterodactylCredentialRole, PterodactylCredential>{
    role: credential,
  });

  /// Persists [credentials] as one unit: when any add or read-back fails,
  /// every role is put back to the value Keychain held before, so a failed
  /// replacement never costs the key that already worked.
  ///
  /// `security -i` reads the add command from stdin with the secret as hex,
  /// so nothing reaches argv and security never prompts on the terminal. An
  /// item is deleted before its add because updating an existing item's
  /// access list raises a GUI authorization prompt. Platforms without
  /// Keychain retain the credentials for this process only.
  Future<void> saveAll(
    PterodactylProfile profile,
    Map<PterodactylCredentialRole, PterodactylCredential> credentials,
  ) async {
    if (!Platform.isMacOS) {
      credentials.forEach(
        (PterodactylCredentialRole role, PterodactylCredential credential) =>
            putForSession(profile, role, credential),
      );
      return;
    }
    final Map<PterodactylCredentialRole, String?> previous =
        <PterodactylCredentialRole, String?>{
          for (final PterodactylCredentialRole role in credentials.keys)
            role: await _findPassword(
              keychainAccountFor(profile, role),
              bounded: true,
            ),
        };
    final List<PterodactylCredentialRole> touched =
        <PterodactylCredentialRole>[];
    try {
      for (final MapEntry<PterodactylCredentialRole, PterodactylCredential>
          entry
          in credentials.entries) {
        touched.add(entry.key);
        await _replaceItem(profile, entry.key, entry.value.value);
      }
    } catch (error, stackTrace) {
      final List<Object> rollbackErrors = <Object>[];
      for (final PterodactylCredentialRole role in touched.reversed) {
        final String account = keychainAccountFor(profile, role);
        _session.remove(account);
        final String? value = previous[role];
        try {
          if (value == null) {
            await _deleteItem(account);
          } else {
            await _replaceItem(profile, role, value);
          }
        } catch (rollbackError) {
          rollbackErrors.add(rollbackError);
        }
      }
      if (rollbackErrors.isNotEmpty) {
        throw StateError(
          'Unable to save the Pterodactyl credential in Keychain, and the '
          'previous key could not be put back; enter it again.',
        );
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
    credentials.forEach(
      (PterodactylCredentialRole role, PterodactylCredential credential) =>
          _session[keychainAccountFor(profile, role)] = credential,
    );
  }

  /// Restores a previously read credential after a failed replacement.
  Future<void> restore(
    PterodactylProfile profile,
    PterodactylCredentialRole role,
    PterodactylCredential credential,
  ) => save(profile, role, credential);

  /// Deletes, adds, and reads back one item; throws when any step fails.
  Future<void> _replaceItem(
    PterodactylProfile profile,
    PterodactylCredentialRole role,
    String value,
  ) async {
    final String account = keychainAccountFor(profile, role);
    await _deleteItem(account);
    final String command = <String>[
      'add-generic-password',
      '-a',
      _quoted(account),
      '-s',
      _quoted(keychainService),
      '-D',
      _quoted('Multiplexor Pterodactyl API key'),
      '-j',
      _quoted('Multiplexor ${profile.id} ${role.key} ${profile.origin}'),
      // Reads go through security, so trust it to avoid a GUI prompt each run.
      // Any process of this user can therefore read the item via security.
      '-T',
      _quoted(securityExecutable),
      '-X',
      _hex(value),
      if (keychainPath case final String path) _quoted(path),
    ].join(' ');
    final _SecurityResult added = await _runSecurity(<String>[
      '-i',
    ], input: '$command\n');
    if (added.exitCode != 0) {
      throw StateError(
        'Unable to save the Pterodactyl credential in Keychain.',
      );
    }
    if (await _findPassword(account, bounded: true) != value) {
      throw StateError(
        'Keychain did not return the saved Pterodactyl credential; it was '
        'not stored.',
      );
    }
  }

  Future<void> remove(
    PterodactylProfile profile,
    PterodactylCredentialRole role,
  ) async {
    final String account = keychainAccountFor(profile, role);
    _session.remove(account);
    if (!Platform.isMacOS) return;
    await _deleteItem(account);
  }

  Future<String?> _findPassword(String account, {bool bounded = false}) async {
    final List<String> arguments = <String>[
      'find-generic-password',
      '-a',
      account,
      '-s',
      keychainService,
      '-w',
      ?keychainPath,
    ];
    final int exitCode;
    final String output;
    if (bounded) {
      final _SecurityResult result = await _runSecurity(arguments);
      exitCode = result.exitCode;
      output = result.stdout;
    } else {
      // Unbounded: an item from an older release may still raise a GUI
      // access prompt that the operator needs time to answer.
      final ProcessResult result = await Process.run(
        securityExecutable,
        arguments,
        runInShell: false,
      );
      exitCode = result.exitCode;
      output = result.stdout.toString();
    }
    if (exitCode == 44) return null;
    if (exitCode != 0) {
      throw StateError(
        'Unable to read the Pterodactyl credential from Keychain.',
      );
    }
    String value = output;
    if (value.endsWith('\n')) value = value.substring(0, value.length - 1);
    if (value.endsWith('\r')) value = value.substring(0, value.length - 1);
    return value;
  }

  Future<void> _deleteItem(String account) async {
    final _SecurityResult result = await _runSecurity(<String>[
      'delete-generic-password',
      '-a',
      account,
      '-s',
      keychainService,
      ?keychainPath,
    ]);
    if (result.exitCode != 0 && result.exitCode != 44) {
      throw StateError(
        'Unable to remove the Pterodactyl credential from Keychain.',
      );
    }
  }

  Future<_SecurityResult> _runSecurity(
    List<String> arguments, {
    String? input,
  }) async {
    final Process process = await Process.start(
      securityExecutable,
      arguments,
      runInShell: false,
    );
    final Future<String> stdoutText = process.stdout
        .transform(utf8.decoder)
        .join();
    final Future<void> stderrDrained = process.stderr.drain<void>();
    if (input != null) process.stdin.write(input);
    // A process that exits without reading stdin breaks the pipe; its exit
    // code carries the real outcome.
    unawaited(process.stdin.close().catchError((Object _) {}));
    final int exitCode;
    try {
      exitCode = await process.exitCode.timeout(keychainTimeout);
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
      throw StateError(
        'Keychain did not answer within ${keychainTimeout.inSeconds} s. '
        'Unlock the login keychain or answer the macOS prompt, then retry.',
      );
    }
    final String stdoutValue = await stdoutText;
    await stderrDrained;
    return _SecurityResult(exitCode, stdoutValue);
  }

  /// Quotes one argument for the `security -i` tokenizer.
  static String _quoted(String value) {
    if (value.contains(RegExp(r'[\x00\n\r]'))) {
      throw ArgumentError.value(value, 'value', 'must be a single line');
    }
    return '"${value.replaceAll(r'\', r'\\').replaceAll('"', r'\"')}"';
  }

  static String _hex(String value) => utf8
      .encode(value)
      .map((int byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();

  static String _environmentId(String profileId) {
    final StringBuffer encoded = StringBuffer();
    for (final int codeUnit in profileId.codeUnits) {
      if ((codeUnit >= 0x30 && codeUnit <= 0x39) ||
          (codeUnit >= 0x61 && codeUnit <= 0x7a)) {
        encoded.writeCharCode(codeUnit >= 0x61 ? codeUnit - 0x20 : codeUnit);
      } else {
        encoded.write('_${codeUnit.toRadixString(16).toUpperCase()}');
      }
    }
    return encoded.toString();
  }
}

final class _SecurityResult {
  const _SecurityResult(this.exitCode, this.stdout);

  final int exitCode;
  final String stdout;
}
