import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:yaml/yaml.dart';

/// A local plugin or mod jar and the identity used to find older copies of
/// the same plugin on a server.
final class PterodactylPluginJar {
  PterodactylPluginJar._({
    required this.file,
    required this.fileName,
    required this.pluginId,
    required this.isMod,
  }) : stem = stemOf(fileName);

  final File file;
  final String fileName;

  /// Name or mod ID from the jar's descriptor, when it has one.
  final String? pluginId;

  /// File name without extension and version, such as `worldedit-bukkit`.
  final String stem;

  /// Carries a Fabric, Forge, or NeoForge descriptor, so it belongs in mods.
  final bool isMod;

  static const List<String> _descriptors = <String>[
    'paper-plugin.yml',
    'plugin.yml',
    'fabric.mod.json',
    'META-INF/neoforge.mods.toml',
    'META-INF/mods.toml',
  ];

  static final RegExp _versionTail = RegExp(r'^(.+?)(?:[-_+ .]v?\d.*)?$');
  static final RegExp _modId = RegExp(
    r'''^\s*modId\s*=\s*["']([^"']+)["']''',
    multiLine: true,
  );

  static Future<PterodactylPluginJar> read(File file) async {
    final String fileName = file.uri.pathSegments.last;
    if (!fileName.toLowerCase().endsWith('.jar')) {
      throw FormatException('$fileName is not a .jar file.');
    }
    if (!await file.exists()) {
      throw FormatException('$fileName does not exist.');
    }
    final InputFileStream input = InputFileStream(file.path);
    try {
      Archive? archive;
      try {
        archive = ZipDecoder().decodeStream(input);
      } on Object {
        archive = null;
      }
      // The decoder answers non-zip input with an empty archive.
      if (archive == null || archive.isEmpty) {
        throw FormatException('$fileName is not a readable jar.');
      }
      String? pluginId;
      bool isMod = false;
      for (final String descriptor in _descriptors) {
        final ArchiveFile? entry = archive.findFile(descriptor);
        final Uint8List? bytes = entry?.readBytes();
        if (bytes == null) continue;
        isMod = !descriptor.endsWith('.yml');
        pluginId = _idFrom(
          descriptor,
          utf8.decode(bytes, allowMalformed: true),
        );
        if (pluginId != null) break;
      }
      return PterodactylPluginJar._(
        file: file,
        fileName: fileName,
        pluginId: pluginId,
        isMod: isMod,
      );
    } finally {
      await input.close();
    }
  }

  static String stemOf(String fileName) {
    final String base = fileName.toLowerCase().endsWith('.jar')
        ? fileName.substring(0, fileName.length - 4)
        : fileName;
    return _versionTail.firstMatch(base)?.group(1) ?? base;
  }

  /// Comparison key: case and punctuation differ between jar names and ids.
  static String normalize(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '');

  Set<String> get identityKeys => <String>{
    normalize(stem),
    if (pluginId case final String id) normalize(id),
  }..remove('');

  /// Whether [remoteFileName] is another version of this plugin. Remote jars
  /// are judged by file name so a deploy never downloads the whole folder.
  bool replaces(String remoteFileName) =>
      remoteFileName != fileName &&
      remoteFileName.toLowerCase().endsWith('.jar') &&
      identityKeys.contains(normalize(stemOf(remoteFileName)));

  static String? _idFrom(String descriptor, String text) {
    try {
      if (descriptor.endsWith('.yml')) {
        final Object? document = loadYaml(text);
        final Object? name = document is YamlMap ? document['name'] : null;
        return name is String && name.trim().isNotEmpty ? name.trim() : null;
      }
      if (descriptor.endsWith('.json')) {
        final Object? document = jsonDecode(text);
        final Object? id = document is Map<String, Object?>
            ? document['id']
            : null;
        return id is String && id.trim().isNotEmpty ? id.trim() : null;
      }
      return _modId.firstMatch(text)?.group(1)?.trim();
    } on FormatException {
      // YamlException is a FormatException; a broken descriptor means no id.
      return null;
    }
  }
}
