@TestOn('!windows')
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/machines/machine_tools.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_commands.dart';

void main() {
  late Directory root;
  late HttpServer server;
  late Map<ConsumerProfile, FakeCommands> commands;
  late MachineTools tools;
  late List<int> archive;
  late String checksum;
  late int status;
  final List<Uri> asked = <Uri>[];

  setUp(() async {
    root = Directory.systemTemp.createTempSync('mx-java-');
    final String home = Platform.isMacOS ? 'Contents/Home/' : '';
    final File java = File(p.join(root.path, 'pack/jdk-25/${home}bin/java'))
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/sh\n');
    Process.runSync('chmod', <String>['755', java.path]);
    final String packed = p.join(root.path, 'jdk.tar.gz');
    Process.runSync('tar', <String>[
      '-czf',
      packed,
      '-C',
      p.join(root.path, 'pack'),
      'jdk-25',
    ]);
    archive = File(packed).readAsBytesSync();
    checksum = '${sha256.convert(archive)}';
    status = HttpStatus.ok;
    asked.clear();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((HttpRequest request) async {
      asked.add(request.uri);
      request.response.statusCode = status;
      if (request.uri.path == '/jdk') {
        request.response.add(archive);
      } else {
        request.response.write(
          jsonEncode(<Object?>[
            <String, Object?>{
              'binary': <String, Object?>{
                'package': <String, Object?>{
                  'link': 'http://127.0.0.1:${server.port}/jdk',
                  'checksum': checksum,
                },
              },
            },
          ]),
        );
      }
      await request.response.close();
    });
    commands = <ConsumerProfile, FakeCommands>{
      for (final ConsumerProfile profile in ConsumerProfile.values)
        profile: FakeCommands(),
    };
    tools = MachineTools(
      ManagerContext(rootDir: p.join(root.path, 'workspace'), verbose: false),
      (ConsumerProfile profile) => commands[profile]!,
      javaService: Uri.parse('http://127.0.0.1:${server.port}'),
    );
  });
  tearDown(() async {
    await server.close(force: true);
    root.deleteSync(recursive: true);
  });

  List<String> installed() => <String>[
    for (final FileSystemEntity entity in Directory(
      p.join(root.path, 'workspace/.multiplexor/java'),
    ).listSync())
      p.basename(entity.path),
  ];

  void configure(ConsumerProfile profile, String executable) =>
      commands[profile]!.answer(
        'runtime settings show',
        'java executable: $executable\n',
      );

  /// A Java of [major] that starts.
  String java(int major) {
    final File file = File(p.join(root.path, 'java-$major'))
      ..writeAsStringSync('#!/bin/sh\necho \'openjdk version "$major"\' >&2\n');
    Process.runSync('chmod', <String>['755', file.path]);
    return file.path;
  }

  void configureAll(String executable) {
    for (final ConsumerProfile profile in ConsumerProfile.values) {
      configure(profile, executable);
    }
  }

  test('Java that runs stays where servers use it', () async {
    configureAll(java(25));
    configure(ConsumerProfile.fabric, '/missing/java');
    configure(ConsumerProfile.forge, java(17));
    commands[ConsumerProfile.plugin]!.ports = <int, List<String>>{
      25565: <String>['forge/old-modpack'],
    };
    configure(ConsumerProfile.neoforge, java(21));

    final Map<String, Object?> before = await tools.status();
    expect(before['java'], isNull);
    expect(before['java_needed'], isTrue);

    final String executable = await tools.installJava();
    Iterable<ConsumerProfile> changed() => ConsumerProfile.values.where(
      (ConsumerProfile profile) => commands[profile]!.calls.contains(
        'runtime settings set-java $executable',
      ),
    );
    expect(changed(), <ConsumerProfile>{
      ConsumerProfile.fabric,
      ConsumerProfile.neoforge,
    });
  });

  test('the oldest Java of all platforms is reported', () async {
    configureAll(java(25));
    expect(await tools.status(), containsPair('java_needed', false));
    configure(ConsumerProfile.forge, java(17));
    commands[ConsumerProfile.plugin]!.ports = <int, List<String>>{
      25565: <String>['forge/old-modpack'],
    };
    final Map<String, Object?> status = await tools.status();
    expect(status['java'], 17);
    expect(status['java_needed'], isFalse);
  });

  test('Java lands in the workspace and every platform uses it', () async {
    configureAll('/missing/java');
    final String executable = await tools.installJava();

    expect(File(executable).statSync().modeString(), 'rwxr-xr-x');
    expect(installed(), <String>['jdk-25']);
    expect(asked.first.path, '/v3/assets/latest/25/hotspot');
    expect(asked.first.queryParameters['os'], isIn(<String>['mac', 'linux']));
    for (final FakeCommands platform in commands.values) {
      expect(platform.calls, contains('runtime settings set-java $executable'));
    }
    // Once more finds the same Java and leaves it alone.
    expect(await tools.installJava(), executable);
    expect(installed(), <String>['jdk-25']);
  });

  test('a damaged download is thrown away', () async {
    checksum = 'f' * 64;
    await expectLater(tools.installJava(), throwsStateError);
    expect(installed(), isEmpty);
    expect(commands.values.expand((FakeCommands it) => it.calls), isEmpty);
  });

  test('an unavailable service is named with its answer', () async {
    status = HttpStatus.forbidden;
    await expectLater(
      tools.installJava(),
      throwsA(
        isA<StateError>().having(
          (StateError error) => error.message,
          'message',
          'The Java download is unavailable (127.0.0.1 answered 403)',
        ),
      ),
    );
    expect(installed(), isEmpty);
  });
}
