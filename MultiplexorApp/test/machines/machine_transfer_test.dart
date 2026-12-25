import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/machines/copy_manifest.dart';
import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/machines/machine_connection.dart';
import 'package:multiplexor/services/machines/machine_links.dart';
import 'package:multiplexor/services/machines/machine_protocol.dart';
import 'package:multiplexor/services/machines/machine_server.dart';
import 'package:multiplexor/services/machines/machine_store.dart';
import 'package:multiplexor/services/machines/machine_transfer.dart';
import 'package:multiplexor/services/machines/server_copy_ends.dart';
import 'package:multiplexor/services/machines/server_id.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/native_command_service.dart';
import 'package:multiplexor/services/passthrough_service.dart';
import 'package:multiplexor/services/recovery_runtime.dart';
import 'package:path/path.dart' as p;
import 'package:test/fake.dart';
import 'package:test/test.dart';

import '../support/delete_folder.dart';
import '../support/machine_pipe.dart';

const ServerId lobby = ServerId(ConsumerProfile.plugin, 'lobby');
const ServerId lobbyOnPc = ServerId(
  ConsumerProfile.plugin,
  'lobby',
  machine: 'pc',
);

void main() {
  late Directory temporary;
  late _Workspace here;
  late _Workspace pc;
  late _Workspace ohio;
  late MachineLinks links;
  late ServerCopier copier;

  /// Machine requests seen so far, by method.
  late List<MachineFrame> requests;
  late List<MachinePipe> pipes;

  /// Runs before a machine answers; may cut the connection or throw.
  late void Function(MachineFrame request, MachinePipe pipe) onRequest;

  setUp(() {
    temporary = Directory(
      Directory.systemTemp
          .createTempSync('machine-transfer-')
          .resolveSymbolicLinksSync(),
    );
    addTearDown(() => deleteFolder(temporary));
    here = _Workspace(p.join(temporary.path, 'here'));
    pc = _Workspace(p.join(temporary.path, 'pc'));
    ohio = _Workspace(p.join(temporary.path, 'ohio'));
    requests = <MachineFrame>[];
    pipes = <MachinePipe>[];
    onRequest = (MachineFrame request, MachinePipe pipe) {};

    final MachineStore machines = MachineStore(here.context.metadataDir)
      ..save(testMachine())
      ..save(
        Machine(
          id: 'ohio',
          name: 'Ohio',
          target: 'me@ohio',
          system: MachineSystem.linux,
          architecture: 'x64',
          root: '/srv/multiplexor',
          executable: '/srv/multiplexor/multiplexor',
        ),
      );
    links = MachineLinks(
      machines,
      open: (Machine machine) async {
        final _Workspace workspace = machine.id == 'pc' ? pc : ohio;
        late final MachinePipe pipe;
        pipe = MachinePipe(
          MachineServer(
            consumers: workspace.consumers,
            commandsFor: (ConsumerProfile profile) =>
                PassthroughService(workspace.context, workspace.consumers)
                  ..setConsumerOverride(profile),
            handlers: <String, MachineHandler>{
              for (final MapEntry<String, MachineHandler> entry
                  in serverCopyHandlers(workspace.commands).entries)
                entry.key: (MachineFrame request) {
                  requests.add(request);
                  onRequest(request, pipe);
                  return entry.value(request);
                },
            },
          ),
        );
        pipes.add(pipe);
        return pipe;
      },
    );
    addTearDown(links.close);
    copier = ServerCopier(
      links,
      here.commands,
      retries: List<Duration>.filled(3, Duration.zero),
    );
    here.server('lobby');
  });

  List<String> written() => <String>[
    for (final MachineFrame request in requests)
      if (request.head['method'] == 'copy.write') request.value<String>('path'),
  ];

  test('a server arrives complete and the source stays as it is', () async {
    here.write('lobby', 'world/region/r.0.0.mca', 'chunks' * 1000);
    here.write('lobby', 'plugins/Iris/config.yml', '');
    here.write('lobby', 'logs/latest.log', 'old');
    here.write('lobby', 'crash-reports/crash.txt', 'old');
    here.write('lobby', 'world/session.lock', 'x');
    Directory(here.path('lobby', 'world/datapacks')).createSync();
    final Map<String, String> before = here.tree('lobby');

    final List<double> progress = <double>[];
    final CopiedServer copied = await copier.copy(
      lobby,
      to: 'pc',
      onProgress: (CopyProgress it) => progress.add(it.fraction),
    );

    expect(copied, (name: 'lobby', port: 25565, warning: null));
    expect(pc.read('lobby', 'world/region/r.0.0.mca'), 'chunks' * 1000);
    expect(pc.read('lobby', 'plugins/Iris/config.yml'), '');
    expect(Directory(pc.path('lobby', 'world/datapacks')).existsSync(), isTrue);
    for (final String left in <String>[
      'logs/latest.log',
      'crash-reports',
      'world/session.lock',
    ]) {
      expect(
        FileSystemEntity.typeSync(pc.path('lobby', left)),
        FileSystemEntityType.notFound,
        reason: left,
      );
    }
    expect(here.tree('lobby'), before);
    expect(progress.last, 1);
    expect(progress, orderedEquals(progress.toList()..sort()));
    expect(pc.incoming.existsSync(), isFalse);
  });

  test('the copy starts from its own jar, isolated and unlocked', () async {
    await here.run(<String>['instance', 'lock', 'lobby', '--pin', '1234']);
    await copier.copy(lobby, to: 'pc');
    final Map<String, String> source = pc.fields('lobby', '.server-source');
    expect(source, containsPair('type', 'paper'));
    expect(source, containsPair('mc', '26.3'));
    expect(source, containsPair('isolated', 'true'));
    expect(source.keys, isNot(contains('locked')));
    expect(source.keys, isNot(contains('pin_hash')));
    expect(source['jar'], startsWith(pc.context.rootDir));
    expect(File(source['jar']!).readAsStringSync(), 'the server');
    expect(pc.read('lobby', 'server.jar'), 'the server');
    expect(
      File(pc.path('lobby', 'multiplexor-restart.sh')).existsSync(),
      isTrue,
    );
  }, testOn: '!windows');

  test('heap and flags travel, the Java path does not', () async {
    for (final List<String> setting in <List<String>>[
      <String>['set-heap', '6G'],
      <String>['set-java', '/opt/mac/java'],
    ]) {
      await here.run(<String>[
        'runtime',
        'settings',
        ...setting,
        '--instance',
        'lobby',
      ]);
    }
    await copier.copy(lobby, to: 'pc');
    final Map<String, String> runtime = pc.fields(
      'lobby',
      '.multiplexor-runtime.env',
    );
    expect(runtime, containsPair('HEAP_SIZE', '6G'));
    expect(runtime['JVM_ARGS'], contains('UseG1GC'));
    expect(runtime.keys, isNot(contains('JAVA_EXECUTABLE')));
  });

  test('a taken port moves the copy and its query and RCON ports', () async {
    pc.server('hub');
    pc.usedPorts.add(25566);
    final CopiedServer copied = await copier.copy(lobby, to: 'pc');
    expect(copied.port, 25567);
    final Map<String, String> properties = pc.fields(
      'lobby',
      'server.properties',
    );
    expect(properties, containsPair('server-port', '25567'));
    expect(properties, containsPair('query.port', '25567'));
    expect(properties, containsPair('rcon.port', '35567'));
  });

  test('links become files, also to folders outside the workspace', () async {
    final Directory pack = Directory(p.join(temporary.path, 'my-pack'))
      ..createSync();
    File(p.join(pack.path, 'pack.json')).writeAsStringSync('{}');
    Link(
      here.path('lobby', 'plugins/pack'),
    ).createSync(pack.path, recursive: true);
    await copier.copy(lobby, to: 'pc');
    expect(
      FileSystemEntity.typeSync(
        pc.path('lobby', 'plugins/pack'),
        followLinks: false,
      ),
      FileSystemEntityType.directory,
    );
    expect(pc.read('lobby', 'plugins/pack/pack.json'), '{}');
  }, testOn: '!windows');

  test('an executable file stays executable', () async {
    here.write('lobby', 'start.sh', '#!/bin/sh');
    await Process.run('chmod', <String>['+x', here.path('lobby', 'start.sh')]);
    await copier.copy(lobby, to: 'pc');
    expect(
      File(pc.path('lobby', 'start.sh')).statSync().modeString(),
      startsWith('rwx'),
    );
    expect(
      File(pc.path('lobby', 'eula.txt')).statSync().modeString(),
      startsWith('rw-'),
    );
  }, testOn: '!windows');

  test('a copy from a machine arrives here, under another name', () async {
    pc.server('lobby');
    pc.write('lobby', 'world/level.dat', 'from the pc');
    final CopiedServer copied = await copier.copy(
      lobbyOnPc,
      to: localMachine,
      name: 'lobby-pc',
    );
    expect(copied, (name: 'lobby-pc', port: 25566, warning: null));
    expect(here.read('lobby-pc', 'world/level.dat'), 'from the pc');
  });

  test('a copy between two machines runs through this one', () async {
    pc.server('lobby');
    pc.write('lobby', 'world/level.dat', 'x' * (copyChunk * 2 + 17));
    await copier.copy(lobbyOnPc, to: 'ohio');
    expect(ohio.tree('lobby')['world/level.dat'], 'x' * (copyChunk * 2 + 17));
    expect(Directory(p.dirname(here.path('lobby', ''))).listSync(), isNotEmpty);
    expect(here.incoming.existsSync(), isFalse);
  });

  test('a dropped connection resumes at the file it stopped on', () async {
    for (int index = 0; index < 200; index++) {
      here.write('lobby', 'world/region/r.$index.mca', 'chunk $index');
    }
    int writes = 0;
    onRequest = (MachineFrame request, MachinePipe pipe) {
      if (request.head['method'] == 'copy.write' && ++writes == 150) pipe.cut();
    };
    await copier.copy(lobby, to: 'pc');
    expect(pc.tree('lobby')['world/region/r.199.mca'], 'chunk 199');
    // Only what was under way when the line dropped goes twice.
    expect(written().length, lessThan(200 + 10 + copyWindow));
    expect(
      requests.where((MachineFrame it) => it.head['method'] == 'copy.describe'),
      isEmpty,
    );
  });

  test('a line that stays down keeps what arrived for the next run', () async {
    for (int index = 0; index < 100; index++) {
      here.write('lobby', 'world/region/r.$index.mca', 'chunk $index');
    }
    int writes = 0;
    onRequest = (MachineFrame request, MachinePipe pipe) {
      if (request.head['method'] != 'copy.write' || ++writes <= 80) return;
      pipe.cut();
      throw StateError('The line is dead');
    };
    await expectLater(
      copier.copy(lobby, to: 'pc'),
      throwsA(
        isA<MachineOffline>().having(
          (MachineOffline it) => it.message,
          'message',
          allOf(contains('PC'), contains('again')),
        ),
      ),
    );
    expect(Directory(pc.path('lobby', '')).existsSync(), isFalse);

    onRequest = (MachineFrame request, MachinePipe pipe) {};
    requests.clear();
    here.write('lobby', 'world/region/r.0.mca', 'changed since');
    await copier.copy(lobby, to: 'pc');
    expect(written(), contains('world/region/r.0.mca'));
    expect(written().length, lessThan(60));
    expect(pc.read('lobby', 'world/region/r.0.mca'), 'changed since');
    expect(pc.read('lobby', 'world/region/r.99.mca'), 'chunk 99');
  });

  test('a line lost while finishing is no failure', () async {
    bool cut = false;
    onRequest = (MachineFrame request, MachinePipe pipe) {
      if (request.head['method'] != 'copy.finish' || cut) return;
      cut = true;
      pipe.cut();
    };
    expect((await copier.copy(lobby, to: 'pc')).port, 25565);
    expect(pc.read('lobby', 'server.jar'), 'the server');
  });

  test('a file that changes on the way stops the copy', () async {
    here.write('lobby', 'world/level.dat', 'before');
    onRequest = (MachineFrame request, MachinePipe pipe) {
      if (request.head['method'] == 'copy.begin') {
        here.write('lobby', 'world/level.dat', 'after!');
      }
    };
    await expectLater(
      copier.copy(lobby, to: 'pc'),
      throwsA(
        isA<MachineFailure>().having(
          (MachineFailure it) => it.message,
          'message',
          contains('world/level.dat'),
        ),
      ),
    );
    expect(Directory(pc.path('lobby', '')).existsSync(), isFalse);
  });

  test('a stopped copy leaves no server and continues later', () async {
    for (int index = 0; index < 100; index++) {
      here.write('lobby', 'world/region/r.$index.mca', 'chunk $index');
    }
    final Map<String, String> before = here.tree('lobby');
    int writes = 0;
    onRequest = (MachineFrame request, MachinePipe pipe) {
      if (request.head['method'] == 'copy.write' && ++writes == 50) {
        copier.stop();
      }
    };
    await expectLater(
      copier.copy(lobby, to: 'pc'),
      throwsA(isA<CopyStopped>()),
    );
    expect(Directory(pc.path('lobby', '')).existsSync(), isFalse);

    requests.clear();
    await ServerCopier(links, here.commands).copy(lobby, to: 'pc');
    expect(written().length, lessThan(100));
    expect(pc.read('lobby', 'world/region/r.99.mca'), 'chunk 99');
    expect(here.tree('lobby'), before);
  });

  test(
    'an install that was cut short is finished by the next session',
    () async {
      await copier.copy(lobby, to: 'pc');
      final Map<String, String> complete = pc.fields('lobby', '.server-source');
      final LocalCopyTarget target = LocalCopyTarget(
        pc.commands,
        ConsumerProfile.plugin,
        'lobby',
      );
      // What a session leaves that ended right after moving the files.
      pc.write(
        'lobby',
        '.server-source',
        <String>[
          for (final MapEntry<String, String> field in complete.entries)
            if (field.key != 'jar' && field.key != 'copy')
              '${field.key}=${field.value}',
          'arriving=${complete['copy']}',
        ].join('\n'),
      );
      Link(pc.path('lobby', 'server.jar')).deleteSync();
      pc.write('lobby', 'server.jar', 'the server');

      final CopyManifest manifest = await LocalCopySource(
        here.commands,
        ConsumerProfile.plugin,
        'lobby',
      ).describe();
      final CopyManifest same = CopyManifest(
        id: complete['copy']!,
        server: manifest.server,
        source: manifest.source,
        settings: manifest.settings,
        files: manifest.files,
        directories: manifest.directories,
      );
      expect(await target.begin(same), isEmpty);
      expect((await target.finish()).port, 25565);
      expect(pc.fields('lobby', '.server-source'), complete);
      expect(
        FileSystemEntity.isLinkSync(pc.path('lobby', 'server.jar')),
        isTrue,
      );
    },
    testOn: '!windows',
  );

  test('leftovers that cannot be deleted do not fail a copy', () async {
    final Directory held = Directory(
      p.join(pc.incoming.path, 'lobby', 'part-held'),
    )..createSync(recursive: true);
    File(p.join(held.path, '0')).writeAsStringSync('open elsewhere');
    await Process.run('chmod', <String>['500', held.path]);
    addTearDown(() => Process.run('chmod', <String>['700', held.path]));
    expect((await copier.copy(lobby, to: 'pc')).name, 'lobby');
    expect(pc.read('lobby', 'server.jar'), 'the server');
  }, testOn: '!windows');

  test('a copy stopped while it waits to reconnect ends there', () async {
    pc.server('survival');
    for (int index = 0; index < 100; index++) {
      pc.write('survival', 'world/region/r.$index.mca', 'chunk $index');
    }
    const ServerId survival = ServerId(
      ConsumerProfile.plugin,
      'survival',
      machine: 'pc',
    );
    final ServerCopier first = ServerCopier(
      links,
      here.commands,
      retries: const <Duration>[Duration(milliseconds: 300)],
    );
    int reads = 0;
    onRequest = (MachineFrame request, MachinePipe pipe) {
      if (request.head['method'] == 'copy.read' && ++reads == 50) {
        pipe.cut();
        Timer(const Duration(milliseconds: 50), first.stop);
      }
    };
    await expectLater(
      first.copy(survival, to: localMachine),
      throwsA(isA<CopyStopped>()),
    );

    int slow = 0;
    onRequest = (MachineFrame request, MachinePipe pipe) {
      // Keeps the second copy busy past the first one's waiting time.
      if (request.head['method'] == 'copy.read' && ++slow <= 10) {
        sleep(const Duration(milliseconds: 40));
      }
    };
    await ServerCopier(links, here.commands).copy(survival, to: localMachine);
    expect(here.read('survival', 'world/region/r.99.mca'), 'chunk 99');
  });

  test('a copy to this computer stops cleanly at any file', () async {
    pc.server('survival');
    for (int index = 0; index < 300; index++) {
      pc.write('survival', 'world/region/r.$index.mca', 'chunk $index');
    }
    for (final int stopAt in <int>[20, 90, 170, 260]) {
      final ServerCopier stopped = ServerCopier(links, here.commands);
      int reads = 0;
      onRequest = (MachineFrame request, MachinePipe pipe) {
        if (request.head['method'] == 'copy.read' && ++reads == stopAt ~/ 2) {
          Timer(const Duration(milliseconds: 3), stopped.stop);
        }
      };
      await expectLater(
        stopped.copy(
          const ServerId(ConsumerProfile.plugin, 'survival', machine: 'pc'),
          to: localMachine,
          name: 'copy-$stopAt',
        ),
        throwsA(isA<CopyStopped>()),
      );
      expect(pipes.where((MachinePipe it) => !it.closed), isEmpty);
    }
  });

  test('a copy that lost its line while finishing can be stopped', () async {
    onRequest = (MachineFrame request, MachinePipe pipe) {
      if (request.head['method'] != 'copy.finish') return;
      pipe.cut();
      Timer(const Duration(milliseconds: 20), copier.stop);
      throw StateError('The line is dead');
    };
    copier = ServerCopier(
      links,
      here.commands,
      retries: const <Duration>[Duration(milliseconds: 200)],
    );
    await expectLater(
      copier.copy(lobby, to: 'pc'),
      throwsA(isA<CopyStopped>()),
    );
  });

  group('refuses', () {
    Future<void> refused(Object message, {ServerId from = lobby}) async {
      await expectLater(
        copier.copy(from, to: 'pc'),
        throwsA(
          predicate(
            (Object error) => '$error'.contains(message as Pattern),
            'mentions $message',
          ),
        ),
      );
      expect(written(), isEmpty);
    }

    test('a running server', () async {
      here.runtime.running.add('lobby');
      await refused('Stop lobby');
    });

    test('a name that is taken, before reading the server', () async {
      pc.server('lobby');
      final Map<String, String> before = pc.tree('lobby');
      await refused('already');
      expect(pc.tree('lobby'), before);
    });

    test('a member of a Velocity network', () async {
      File(
        here.path('lobby', '.server-source'),
      ).writeAsStringSync('type=paper\nmc=26.3\nnetwork=main\n');
      await refused('network main');
    });

    test('a proxy', () async {
      File(
        here.path('lobby', '.server-source'),
      ).writeAsStringSync('type=velocity\n');
      await refused('Velocity');
    });

    test('a missing server', () async {
      await refused(
        'ghost',
        from: const ServerId(ConsumerProfile.plugin, 'ghost'),
      );
    });

    test('a copy to the machine it is on', () async {
      pc.server('lobby');
      await refused('already on PC', from: lobbyOnPc);
    });
  });

  test('a manifest cannot reach outside the new server', () {
    CopyManifest manifest(String path) => CopyManifest(
      id: 'a' * 32,
      server: 'lobby',
      source: const <String, String>{},
      settings: const <String, String>{},
      files: <CopyFile>[
        CopyFile(path: path, size: 1, sha256: 'b' * 64, executable: false),
      ],
      directories: const <String>[],
    );
    for (final String path in <String>[
      '../outside',
      'world/../../outside',
      '/etc/passwd',
      r'world\..\..\outside',
      'world//level.dat',
      '',
    ]) {
      expect(
        () => CopyManifest.fromJson(manifest(path).toJson()),
        throwsFormatException,
        reason: path,
      );
    }
    final CopyManifest fine = manifest('world/region/r.0.0.mca');
    expect(
      CopyManifest.fromJson(fine.toJson()).files.single.path,
      'world/region/r.0.0.mca',
    );
  });

  test('names the other system cannot hold are found first', () {
    CopyManifest manifest(List<String> paths) => CopyManifest(
      id: 'a' * 32,
      server: 'lobby',
      source: const <String, String>{},
      settings: const <String, String>{},
      files: <CopyFile>[
        for (final String path in paths)
          CopyFile(path: path, size: 1, sha256: 'b' * 64, executable: false),
      ],
      directories: const <String>[],
    );
    expect(
      manifest(<String>['a/World.dat', 'a/world.dat']).problemOn('macos'),
      contains('a/world.dat'),
    );
    expect(
      manifest(<String>['a/World.dat', 'a/world.dat']).problemOn('linux'),
      isNull,
    );
    for (final String name in <String>['a:b', 'nul.txt', 'trailing.', 'a?']) {
      expect(
        manifest(<String>['maps/$name']).problemOn('windows'),
        contains(name),
      );
      expect(manifest(<String>['maps/$name']).problemOn('linux'), isNull);
    }
  });
}

/// A Multiplexor workspace in a temporary folder.
final class _Workspace {
  _Workspace(String root)
    : context = ManagerContext(rootDir: root, verbose: false) {
    Directory(root).createSync();
    consumers.ensureConsumerDirs(ConsumerProfile.plugin);
  }

  final ManagerContext context;
  late final ConsumerService consumers = ConsumerService(context);
  final Set<int> usedPorts = <int>{};
  final _FakeRuntime runtime = _FakeRuntime();

  late final NativeCommandService commands = NativeCommandService(
    context: context,
    consumerService: consumers,
    portInUse: (int port) async => usedPorts.contains(port),
    recoveryRuntime: runtime,
    javaInspector: (String executable) async => 25,
    processExecutor: (String program, List<String> arguments) async =>
        ProcessResult(0, 0, '', ''),
  );

  String get _instances =>
      p.join(consumers.rootFor(ConsumerProfile.plugin), 'instances');

  Directory get incoming => Directory('$_instances.incoming');

  String path(String server, String file) => p.join(_instances, server, file);

  void server(String name) {
    final File jar = File(
      p.join(
        consumers.rootFor(ConsumerProfile.plugin),
        'builds',
        'paper',
        'paper.jar',
      ),
    );
    jar
      ..createSync(recursive: true)
      ..writeAsStringSync('the server');
    write(
      name,
      '.server-source',
      'type=paper\nmc=26.3\nlaunch=jar\njar=${jar.path}',
    );
    write(name, 'eula.txt', 'eula=true\n');
    write(
      name,
      'server.properties',
      'server-port=25565\nquery.port=25565\nrcon.port=35565\nmotd=Hi\n',
    );
    if (Platform.isWindows) {
      write(name, 'server.jar', 'the server');
    } else {
      Link(path(name, 'server.jar')).createSync(jar.path);
    }
  }

  void write(String server, String file, String text) =>
      File(path(server, file))
        ..createSync(recursive: true)
        ..writeAsBytesSync(Uint8List.fromList(text.codeUnits));

  String read(String server, String file) =>
      File(path(server, file)).readAsStringSync();

  Map<String, String> tree(String server) => <String, String>{
    for (final File file in Directory(
      path(server, ''),
    ).listSync(recursive: true).whereType<File>())
      p.posix.joinAll(p.split(p.relative(file.path, from: path(server, '')))):
          file.readAsStringSync(),
  };

  Map<String, String> fields(String server, String file) => <String, String>{
    for (final String line in File(path(server, file)).readAsLinesSync())
      if (line.contains('='))
        line.substring(0, line.indexOf('=')): line.substring(
          line.indexOf('=') + 1,
        ),
  };

  Future<void> run(List<String> args) async {
    final result = await commands.execute(args, stream: false);
    expect(result.exitCode, 0, reason: result.stderr);
  }
}

final class _FakeRuntime extends Fake implements RecoveryRuntime {
  final Set<String> running = <String>{};

  @override
  Future<bool> isRunning(ConsumerProfile profile, String instance) async =>
      running.contains(instance);
}
