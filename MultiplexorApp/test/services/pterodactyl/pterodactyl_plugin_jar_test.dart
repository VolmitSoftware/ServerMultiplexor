import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:multiplexor/services/pterodactyl/pterodactyl_plugin_jar.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;

  setUp(() {
    directory = Directory.systemTemp.createTempSync('multiplexor-plugin-jar-');
  });
  tearDown(() => directory.deleteSync(recursive: true));

  File jar(String name, Map<String, String> entries) {
    final Archive archive = Archive();
    entries.forEach((String path, String content) {
      final List<int> bytes = utf8.encode(content);
      archive.addFile(ArchiveFile(path, bytes.length, bytes));
    });
    return File('${directory.path}/$name')
      ..writeAsBytesSync(ZipEncoder().encodeBytes(archive));
  }

  test('reads the plugin name from plugin.yml', () async {
    final PterodactylPluginJar plugin = await PterodactylPluginJar.read(
      jar('Iris-4.0.1-26.1.jar', <String, String>{
        'plugin.yml': 'name: Iris\nversion: 4.0.1\nmain: com.volmit.Iris\n',
      }),
    );

    expect(plugin.fileName, 'Iris-4.0.1-26.1.jar');
    expect(plugin.pluginId, 'Iris');
    expect(plugin.isMod, isFalse);
  });

  test('prefers paper-plugin.yml and reads mod ids', () async {
    expect(
      (await PterodactylPluginJar.read(
        jar('a.jar', <String, String>{
          'paper-plugin.yml': 'name: PaperName\n',
          'plugin.yml': 'name: LegacyName\n',
        }),
      )).pluginId,
      'PaperName',
    );
    final PterodactylPluginJar fabric = await PterodactylPluginJar.read(
      jar('b.jar', <String, String>{
        'fabric.mod.json': '{"id": "fabric-thing", "version": "1"}',
      }),
    );
    expect(fabric.pluginId, 'fabric-thing');
    expect(fabric.isMod, isTrue);
    expect(
      (await PterodactylPluginJar.read(
        jar('c.jar', <String, String>{
          'META-INF/neoforge.mods.toml':
              'modLoader="javafml"\n[[mods]]\nmodId="neo_mod"\n',
        }),
      )).pluginId,
      'neo_mod',
    );
    expect(
      (await PterodactylPluginJar.read(
        jar('d.jar', <String, String>{
          'META-INF/mods.toml': "[[mods]]\n  modId = 'forge_mod'\n",
        }),
      )).pluginId,
      'forge_mod',
    );
  });

  test('falls back to the file name before the version', () async {
    final PterodactylPluginJar plugin = await PterodactylPluginJar.read(
      jar('worldedit-bukkit-7.3.0.jar', <String, String>{'x.txt': 'x'}),
    );

    expect(plugin.pluginId, isNull);
    expect(plugin.stem, 'worldedit-bukkit');
  });

  test('derives file-name stems without versions', () {
    expect(PterodactylPluginJar.stemOf('Iris-4.0.1.jar'), 'Iris');
    expect(
      PterodactylPluginJar.stemOf('fabric-api-0.100.0+1.21.jar'),
      'fabric-api',
    );
    expect(PterodactylPluginJar.stemOf('EssentialsX_v2.20.jar'), 'EssentialsX');
    expect(PterodactylPluginJar.stemOf('Adapt.JAR'), 'Adapt');
  });

  test('matches older remote versions of the same plugin only', () async {
    final PterodactylPluginJar plugin = await PterodactylPluginJar.read(
      jar('Iris-4.0.1.jar', <String, String>{'plugin.yml': 'name: Iris\n'}),
    );

    expect(plugin.replaces('Iris-3.9.jar'), isTrue);
    expect(plugin.replaces('iris.jar'), isTrue);
    expect(plugin.replaces('Iris-4.0.1.jar'), isFalse);
    expect(plugin.replaces('IrisAddon-1.0.jar'), isFalse);
    expect(plugin.replaces('Iris-3.9.jar.disabled'), isFalse);
  });

  test('rejects a file that is not a jar archive', () async {
    final File broken = File('${directory.path}/broken.jar')
      ..writeAsStringSync('not a zip');

    await expectLater(
      PterodactylPluginJar.read(broken),
      throwsA(
        isA<FormatException>().having(
          (FormatException error) => error.message,
          'message',
          contains('broken.jar'),
        ),
      ),
    );
  });
}
