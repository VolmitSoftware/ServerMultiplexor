import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../models/consumer_profile.dart';
import '../projects/project_workspace.dart';
import '../../utils/process_runner.dart';
import '../java_runtime.dart';
import '../manager_context.dart';
import '../server_commands.dart';
import 'machine_protocol.dart';
import 'machine_server.dart';

/// Newest Java any supported server needs; see [minimumMinecraftJava].
const int machineJava = 25;

/// The side of the setup that runs on the machine being set up.
final class MachineTools {
  MachineTools(this.context, this.commandsFor, {Uri? javaService})
    : _javaService = javaService ?? Uri.https('api.adoptium.net');

  final ManagerContext context;
  final ServerCommands Function(ConsumerProfile) commandsFor;
  final Uri _javaService;

  Map<String, MachineHandler> get handlers => <String, MachineHandler>{
    'tools': (MachineFrame request) async => MachineFrame(await status()),
    'java.install': (MachineFrame request) async =>
        MachineFrame(<String, Object?>{'java': await installJava()}),
  };

  Future<Map<String, Object?>> status() async {
    final Map<ConsumerProfile, int?> java = await _javaVersions();
    return <String, Object?>{
      'java': java.values.contains(null)
          ? null
          : java.values.nonNulls.reduce(math.min),
      'java_needed': (await _withoutJava(java)).isNotEmpty,
      'tmux': Platform.isWindows || await _works('tmux', <String>['-V']),
      'free': await projectFreeBytes(context.rootDir),
    };
  }

  /// What the servers of each platform start with, null where nothing runs.
  Future<Map<ConsumerProfile, int?>> _javaVersions() async {
    final Map<String, Future<int?>> versions = <String, Future<int?>>{};
    final Map<ConsumerProfile, int?> found = <ConsumerProfile, int?>{};
    for (final ConsumerProfile profile in ConsumerProfile.values) {
      final String executable = await _configuredJava(profile);
      found[profile] = await (versions[executable] ??= _javaOf(executable));
    }
    return found;
  }

  static Future<int?> _javaOf(String executable) async {
    try {
      return await inspectJavaRuntime(executable);
    } on StateError {
      return null;
    }
  }

  /// An older Java stays where servers use it: they may need that one.
  Future<List<ConsumerProfile>> _withoutJava(
    Map<ConsumerProfile, int?> java,
  ) async {
    final Iterable<String> servers = (await commandsFor(
      ConsumerProfile.plugin,
    ).configuredInstancePorts()).values.expand((List<String> names) => names);
    return <ConsumerProfile>[
      for (final MapEntry<ConsumerProfile, int?> it in java.entries)
        if (it.value == null ||
            it.value! < machineJava &&
                !servers.any(
                  (String name) => name.startsWith('${it.key.shortName}/'),
                ))
          it.key,
    ];
  }

  Future<String> _configuredJava(ConsumerProfile profile) async {
    final CapturedResult shown = await commandsFor(
      profile,
    ).capture(<String>['runtime', 'settings', 'show']);
    return RegExp(
          r'^java executable: (.+)$',
          multiLine: true,
        ).firstMatch(shown.stdout)?[1]?.trim() ??
        'java';
  }

  static Future<bool> _works(String program, List<String> arguments) async {
    try {
      return (await Process.run(program, arguments)).exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  /// Unpacks Eclipse Temurin into the workspace and makes it the default of
  /// the platforms that need one. Returns the executable.
  Future<String> installJava() async {
    final HttpClient client = HttpClient()
      ..userAgent = 'Multiplexor'
      ..connectionTimeout = const Duration(seconds: 20);
    final Directory home = Directory(p.join(context.metadataDir, 'java'));
    final Directory stage = await Directory(
      home.path,
    ).create(recursive: true).then((_) => home.createTemp('.unpacking-'));
    try {
      final Map<String, Object?> package = await _javaPackage(client);
      final File archive = File(p.join(stage.path, 'java-archive'));
      final HttpClientResponse response = await _get(
        client,
        Uri.parse(package['link']! as String),
      );
      await response.pipe(archive.openWrite());
      final Digest digest = await sha256.bind(archive.openRead()).first;
      if ('$digest' != package['checksum']) {
        throw StateError('The Java download arrived damaged');
      }
      final ProcessResult unpacked = await Process.run(_tar, <String>[
        '-xf',
        archive.path,
        '-C',
        stage.path,
      ]);
      if (unpacked.exitCode != 0) {
        throw StateError('Unpacking Java failed: ${unpacked.stderr}');
      }
      await archive.delete();
      final Directory unpackedJava = stage
          .listSync()
          .whereType<Directory>()
          .single;
      final Directory target = Directory(
        p.join(home.path, p.basename(unpackedJava.path)),
      );
      if (!target.existsSync()) await unpackedJava.rename(target.path);
      final String executable = p.joinAll(<String>[
        target.path,
        if (Platform.isMacOS) ...<String>['Contents', 'Home'],
        'bin',
        Platform.isWindows ? 'java.exe' : 'java',
      ]);
      for (final ConsumerProfile profile in await _withoutJava(
        await _javaVersions(),
      )) {
        final CapturedResult saved = await commandsFor(
          profile,
        ).capture(<String>['runtime', 'settings', 'set-java', executable]);
        if (!saved.success) throw StateError(saved.stderr.trim());
      }
      return executable;
    } finally {
      client.close(force: true);
      await stage.delete(recursive: true);
    }
  }

  /// Another `tar` in the PATH of a Windows machine may not read zip files.
  static final String _tar = Platform.isWindows
      ? p.join(
          Platform.environment['SystemRoot'] ?? r'C:\Windows',
          'System32',
          'tar.exe',
        )
      : 'tar';

  Future<Map<String, Object?>> _javaPackage(HttpClient client) async {
    final HttpClientResponse response = await _get(
      client,
      _javaService.replace(
        path: '/v3/assets/latest/$machineJava/hotspot',
        queryParameters: <String, String>{
          'architecture': MachineServer.architecture == 'arm64'
              ? 'aarch64'
              : MachineServer.architecture,
          'image_type': 'jdk',
          'os': Platform.isMacOS ? 'mac' : Platform.operatingSystem,
          'vendor': 'eclipse',
        },
      ),
    );
    final Object? answer = jsonDecode(await utf8.decoder.bind(response).join());
    if (answer case [
      {'binary': {'package': final Map<String, Object?> found}},
    ] when found['link'] is String && found['checksum'] is String) {
      return found;
    }
    throw StateError(
      'Eclipse Temurin has no Java $machineJava for this system',
    );
  }

  static Future<HttpClientResponse> _get(HttpClient client, Uri uri) async {
    final HttpClientResponse response = await (await client.getUrl(
      uri,
    )).close();
    if (response.statusCode != HttpStatus.ok) {
      await response.listen(null).cancel();
      throw StateError(
        'The Java download is unavailable '
        '(${uri.host} answered ${response.statusCode})',
      );
    }
    return response;
  }
}
