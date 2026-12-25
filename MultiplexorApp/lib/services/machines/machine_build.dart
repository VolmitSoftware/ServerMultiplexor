import 'dart:io';

import 'package:path/path.dart' as p;

import '../../cli/command_help.dart';
import '../../utils/source_build_id.dart';
import '../self_update_installer.dart';
import '../self_update_release.dart';
import '../self_update_service.dart';
import 'machine.dart';
import 'machine_server.dart';

/// Produces this version of Multiplexor for other computers.
class MachineBuild {
  const MachineBuild({required this.sourceDirectory, required this.release});

  /// The one that made the running program.
  factory MachineBuild.current() => MachineBuild(
    sourceDirectory: p.join(
      isRunningCompiledExecutable()
          ? p.dirname(
              File(Platform.resolvedExecutable).resolveSymbolicLinksSync(),
            )
          : p.dirname(p.dirname(p.dirname(Platform.script.toFilePath()))),
      'MultiplexorApp',
    ),
    release: multiplexorReleaseBuild,
  );

  final String sourceDirectory;
  final bool release;

  /// Whether [executable] can be made here for that system. Otherwise the
  /// machine has to compile the sources itself.
  bool buildsFor(MachineSystem system, String architecture) =>
      release ||
      system == MachineSystem.linux ||
      system.name == Platform.operatingSystem &&
          architecture == MachineServer.architecture;

  Future<File> executable(
    MachineSystem system,
    String architecture,
    Directory output,
  ) async {
    final File built = File(
      p.join(
        output.path,
        system == MachineSystem.windows ? 'multiplexor.exe' : 'multiplexor',
      ),
    );
    if (release) {
      await _download(system, architecture, output, built);
      return built;
    }
    _requireCurrentSources();
    final ProcessResult result = await Process.run('dart', <String>[
      'run',
      'tool/build_exe.dart',
      '--output',
      built.path,
      if (system.name != Platform.operatingSystem ||
          architecture != MachineServer.architecture) ...<String>[
        '--target-os',
        system.name,
        '--target-arch',
        architecture,
      ],
    ], workingDirectory: sourceDirectory);
    if (result.exitCode != 0 || !built.existsSync()) {
      throw StateError(
        'Compiling for ${system.label} failed:\n'
        '${'${result.stdout}${result.stderr}'.trim()}',
      );
    }
    return built;
  }

  /// The sources and the lock file, for a machine that compiles them.
  Future<File> sources(Directory output) async {
    _requireCurrentSources();
    final File archive = File(p.join(output.path, 'sources.tar.gz'));
    final ProcessResult result = await Process.run(
      'tar',
      <String>[
        '-czf',
        archive.path,
        '-C',
        sourceDirectory,
        'bin',
        'lib',
        'tool/build_exe.dart',
        'pubspec.yaml',
        'pubspec.lock',
      ],
      environment: const <String, String>{'COPYFILE_DISABLE': '1'},
    );
    if (result.exitCode != 0) {
      throw StateError('Packing the sources failed: ${result.stderr}');
    }
    return archive;
  }

  void _requireCurrentSources() {
    if (!Directory(p.join(sourceDirectory, 'lib')).existsSync()) {
      throw StateError('The Multiplexor sources are missing: $sourceDirectory');
    }
    if (multiplexorBuildId.isNotEmpty &&
        multiplexorBuildId != sourceBuildId(sourceDirectory)) {
      throw StateError(
        'The sources changed since this Multiplexor started. Restart it first.',
      );
    }
  }

  Future<void> _download(
    MachineSystem system,
    String architecture,
    Directory output,
    File target,
  ) async {
    final bool windows = system == MachineSystem.windows;
    final GithubUpdateClient client = GithubUpdateClient();
    try {
      final SelfUpdateRelease? latest = await client.latest(
        UpdateVersion.parse('0.0.0'),
        UpdatePlatform(
          archiveSuffix:
              '${system.name}-$architecture.${windows ? 'zip' : 'tar.gz'}',
          executableName: windows ? 'multiplexor.exe' : 'multiplexor',
        ),
      );
      if (latest == null || latest.version.text != multiplexorVersion) {
        throw StateError('Update Multiplexor on this computer first.');
      }
      final File archive = File(p.join(output.path, latest.assetName));
      await client.download(latest, archive);
      await extractSelfUpdate(archive, target, p.basename(target.path));
    } finally {
      client.close();
    }
  }
}
