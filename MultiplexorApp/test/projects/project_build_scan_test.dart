import 'dart:io';

import 'package:multiplexor/services/projects/project_build_scan.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory fixture;
  setUp(() {
    fixture = Directory.systemTemp.createTempSync('multiplexor-build-scan-');
  });
  tearDown(() => fixture.deleteSync(recursive: true));

  Future<ProjectSourceTree> tree(Map<String, String> files) async {
    Directory source = Directory(p.join(fixture.path, 'source'));
    if (source.existsSync()) source.deleteSync(recursive: true);
    source.createSync();
    for (MapEntry<String, String> file in files.entries) {
      File(p.join(source.path, file.key))
        ..createSync(recursive: true)
        ..writeAsStringSync(file.value);
    }
    return indexProjectSources(source.path);
  }

  test('builds with exact versions name nothing unpinned', () async {
    ProjectBuildScan scan = scanProjectBuild(
      await tree(<String, String>{
        'settings.gradle':
            "repositories { maven { url = 'https://repo.example.invalid/maven' } }",
        'build.gradle': '''
version = '4.4.0'
dependencies {
    implementation 'com.example:library:1.2.3'
    compileOnly("com.example:api:26.3.build.12")
}
int total = 1 + 2
String name = "a" + version
''',
        'gradle/libs.versions.toml': 'guava = "33.4.8-jre"',
        'gradle/wrapper/gradle-wrapper.properties':
            r'distributionUrl=https\://services.gradle.org/gradle-9.2.0.zip',
        'src/main/resources/notes.json': '{"example": "1.0-SNAPSHOT"}',
      }),
    );
    expect(scan.unpinned, isNull);
    expect(scan.readsBranch, isFalse);
  });

  for (MapEntry<String, String> sample in <String, String>{
    'a snapshot': "implementation 'com.example:library:1.0-SNAPSHOT'",
    'a changing module': "api('com.example:library:1.0') { changing = true }",
    'a changing setter': "api('com.example:library:1.0') { setChanging(true) }",
    'a dynamic version': "implementation 'com.example:library:1.+'",
    'any version': 'implementation("com.example:library:+")',
    'the latest release': "implementation 'com.example:library:latest.release'",
    'a version range': "implementation 'com.example:library:[1.0,2.0)'",
    'an open range': "version { strictly ']1.0,)' }",
    'the local Maven repository': 'repositories { mavenLocal() }',
    'a remote script': "apply from: 'https://example.invalid/shared.gradle'",
    'a download': "new URL('https://example.invalid/a').openStream()",
    'a package manager': "commandLine 'npm', 'install'",
    'the environment': "version = System.getenv('BUILD_VERSION')",
    'the home directory': 'file("\${System.getProperty(\'user.home\')}/a")',
  }.entries) {
    test('a build that uses ${sample.key} is not pinned', () async {
      ProjectBuildScan scan = scanProjectBuild(
        await tree(<String, String>{
          'settings.gradle': '',
          'gradle/dependencies.gradle': sample.value,
        }),
      );
      expect(scan.unpinned, p.join('gradle', 'dependencies.gradle'));
    });
  }

  test('versions kept in properties and catalogs are read too', () async {
    for (MapEntry<String, String> file in <String, String>{
      'gradle.properties': 'libraryVersion=1.+',
      'gradle/libs.versions.toml': 'library = "1.0-SNAPSHOT"',
      'buildSrc/src/main/java/Versions.java': 'String V = "latest.release";',
    }.entries) {
      ProjectBuildScan scan = scanProjectBuild(
        await tree(<String, String>{'build.gradle': '', file.key: file.value}),
      );
      expect(scan.unpinned, p.joinAll(p.posix.split(file.key)));
    }
  });

  test('version ranges for a mod loader are not dependencies', () async {
    ProjectBuildScan scan = scanProjectBuild(
      await tree(<String, String>{
        'build.gradle': "filesMatching('META-INF/neoforge.mods.toml') {}",
        'src/main/resources/META-INF/neoforge.mods.toml':
            'versionRange = "[26.3,)"',
      }),
    );
    expect(scan.unpinned, isNull);
  });

  test('a build file edited after the capture is not trusted', () async {
    ProjectSourceTree captured = await tree(<String, String>{
      'build.gradle': "version = '1.0'",
    });
    File(
      p.join(captured.root, 'build.gradle'),
    ).writeAsStringSync("version = '2.0'");
    expect(scanProjectBuild(captured).unpinned, 'build.gradle');
  });

  test('scripts that ask Git for its branch are recognized', () async {
    for (String script in <String>[
      "commandLine 'git', 'symbolic-ref', '--short', 'HEAD'",
      "commandLine 'git', 'rev-parse', '--abbrev-ref', 'HEAD'",
      "file('.git/refs/remotes/origin/HEAD')",
      "id 'com.gorylenko.gradle-git-properties' version '2.5.0'",
    ]) {
      expect(
        scanProjectBuild(
          await tree(<String, String>{'build.gradle': script}),
        ).readsBranch,
        isTrue,
        reason: script,
      );
    }
  });
}
