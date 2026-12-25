import 'package:path/path.dart' as p;

/// One file of a server that is copied to another machine.
final class CopyFile {
  const CopyFile({
    required this.path,
    required this.size,
    required this.sha256,
    required this.executable,
  });

  /// Relative to the server's folder, with `/` on every system.
  final String path;
  final int size;
  final String sha256;
  final bool executable;
}

/// Everything a copied server consists of.
final class CopyManifest {
  const CopyManifest({
    required this.id,
    required this.server,
    required this.source,
    required this.settings,
    required this.files,
    required this.directories,
  });

  factory CopyManifest.fromJson(Map<String, Object?> json) {
    if (json case {
      'id': final String id,
      'server': final String server,
      'source': final Map<String, Object?> source,
      'settings': final Map<String, Object?> settings,
      'files': final List<Object?> files,
      'directories': final List<Object?> directories,
    } when RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) {
      return CopyManifest(
        id: id,
        server: server,
        source: _fields(source),
        settings: _fields(settings),
        files: <CopyFile>[for (final Object? file in files) _file(file)],
        directories: <String>[
          for (final Object? path in directories) _path(path),
        ],
      );
    }
    throw const FormatException('Invalid server copy');
  }

  /// Marks the installed server, so a repeated last step finds its own work.
  final String id;

  /// The name on the machine it comes from.
  final String server;

  /// The fields of `.server-source` that hold on any machine.
  final Map<String, String> source;

  /// The runtime settings that hold on any machine.
  final Map<String, String> settings;
  final List<CopyFile> files;

  /// Every folder, parents before their children.
  final List<String> directories;

  int get size =>
      files.fold(0, (int total, CopyFile file) => total + file.size);

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'server': server,
    'source': source,
    'settings': settings,
    'files': <Object?>[
      for (final CopyFile file in files)
        <Object?>[file.path, file.size, file.sha256, file.executable],
    ],
    'directories': directories,
  };

  /// Why [system], as `Platform.operatingSystem` names it, cannot hold these
  /// files.
  String? problemOn(String system) {
    if (system == 'linux') return null;
    final Set<String> seen = <String>{};
    for (final String path in <String>[
      ...directories,
      for (final CopyFile file in files) file.path,
    ]) {
      if (system == 'windows' && path.split('/').any(_isInvalidOnWindows)) {
        return 'Windows cannot hold a file with this name: $path';
      }
      if (!seen.add(path.toLowerCase())) {
        return 'Another file has the same name in other letter case: $path';
      }
    }
    return null;
  }

  static bool _isInvalidOnWindows(String name) =>
      RegExp(r'[<>:"|?*\x00-\x1f]|[. ]$').hasMatch(name) ||
      RegExp(
        r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
        caseSensitive: false,
      ).hasMatch(name);

  static CopyFile _file(Object? json) {
    if (json case [
      final Object? path,
      final int size,
      final String sha256,
      final bool executable,
    ] when size >= 0 && RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256)) {
      return CopyFile(
        path: _path(path),
        size: size,
        sha256: sha256,
        executable: executable,
      );
    }
    throw const FormatException('Invalid file in a server copy');
  }

  static String _path(Object? value) {
    if (value is String && isSafePath(value)) return value;
    throw FormatException('Unsafe path in a server copy: $value');
  }

  /// Whether [path] stays inside the folder it is relative to.
  static bool isSafePath(String path) =>
      path.isNotEmpty &&
      !path.contains(RegExp(r'[\\\x00]')) &&
      !p.windows.isAbsolute(path) &&
      p.windows.rootPrefix(path).isEmpty &&
      path
          .split('/')
          .every(
            (String part) => part.isNotEmpty && part != '.' && part != '..',
          );

  static Map<String, String> _fields(Map<String, Object?> json) =>
      <String, String>{
        for (final MapEntry<String, Object?> entry in json.entries)
          if (entry.value case final String value
              when !'${entry.key}$value'.contains(RegExp(r'[\r\n]')) &&
                  !entry.key.contains('='))
            entry.key: value
          else
            entry.key: throw FormatException(
              'Invalid setting in a server copy: ${entry.key}',
            ),
      };
}

/// What became of a copy. A [warning] needs the owner before the first start.
typedef CopiedServer = ({String name, int port, String? warning});
