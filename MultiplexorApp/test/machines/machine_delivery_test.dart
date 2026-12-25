import 'dart:io';

import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/machines/machine_connection.dart';
import 'package:multiplexor/services/machines/machine_delivery.dart';
import 'package:multiplexor/services/machines/machine_links.dart';
import 'package:multiplexor/services/machines/machine_protocol.dart';
import 'package:multiplexor/services/machines/machine_server.dart';
import 'package:multiplexor/services/machines/machine_store.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/services/passthrough_service.dart';
import 'package:multiplexor/services/projects/project_deployment.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_model.dart';
import 'package:multiplexor/services/projects/project_process.dart';
import 'package:multiplexor/services/projects/project_store.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/machine_pipe.dart';

void main() {
  late Directory root;
  late Directory elsewhere;
  late ProjectStore store;
  late ProjectDeployment deployment;
  late File serverSource;
  late bool offline;
  late List<MachinePipe> pipes;
  Map<String, Object?>? forged;

  setUp(() async {
    final Directory temporary = Directory(
      Directory.systemTemp
          .createTempSync('machine-delivery-')
          .resolveSymbolicLinksSync(),
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    root = Directory(p.join(temporary.path, 'here'))..createSync();
    elsewhere = Directory(p.join(temporary.path, 'there'))..createSync();
    serverSource =
        File(
            p.join(
              elsewhere.path,
              'consumers',
              'plugin-consumers',
              'instances',
              'lobby',
              '.server-source',
            ),
          )
          ..createSync(recursive: true)
          ..writeAsStringSync('type=paper\nmc=26.3\n');

    offline = false;
    forged = null;
    pipes = <MachinePipe>[];
    final ManagerContext here = ManagerContext(
      rootDir: root.path,
      verbose: false,
    );
    final ManagerContext there = ManagerContext(
      rootDir: elsewhere.path,
      verbose: false,
    );
    final ConsumerService consumers = ConsumerService(there);
    final MachineStore machines = MachineStore(here.metadataDir)
      ..save(testMachine());
    store = _TestStore(root.path);
    deployment = ProjectDeployment(
      store,
      machines: MachineLinks(
        machines,
        open: (Machine machine) async {
          if (offline) throw const MachineOffline('Connection refused');
          final MachinePipe pipe = MachinePipe(
            MachineServer(
              consumers: consumers,
              commandsFor: (profile) =>
                  PassthroughService(there, consumers)
                    ..setConsumerOverride(profile),
              handlers: <String, MachineHandler>{
                ...machineDeliveryHandlers(there),
                if (forged case final Map<String, Object?> result)
                  'delivery.resolve': (MachineFrame _) async =>
                      MachineFrame(<String, Object?>{'result': result}),
              },
            ),
          );
          pipes.add(pipe);
          return pipe;
        },
      ),
    );
  });

  /// Run [id] of target `iris:bukkit` with one jar.
  Future<void> build(String id, String contents, {String? filename}) async {
    final File file =
        File(
            p.join(
              store.artifactDirectory('iris', 'bukkit').path,
              filename ?? 'Iris-$id.jar',
            ),
          )
          ..createSync(recursive: true)
          ..writeAsStringSync(contents);
    projectAtomicJson(store.runFile(id), <String, Object?>{
      'id': id,
      'status': 'succeeded',
      'targets': <String>['iris:bukkit'],
      'projects': <Object?>[],
      'jobs': <Object?>[
        <String, Object?>{
          'key': 'iris:bukkit',
          'status': 'succeeded',
          'artifacts': <Object?>[
            <String, Object?>{
              'file': file.path,
              'sha256': await projectFileHash(file),
              'size': file.lengthSync(),
              'role': 'runtime',
              'project': 'iris',
              'target': 'bukkit',
              'platforms': <String>['plugin'],
              'minecraftVersions': <String>['26.1-26.3'],
            },
          ],
        },
      ],
    });
  }

  Directory plugins() => Directory(p.join(serverSource.parent.path, 'plugins'));

  Map<String, String> jarsIn(Directory folder) => <String, String>{
    if (folder.existsSync())
      for (final File file in folder.listSync().whereType<File>())
        if (file.path.endsWith('.jar'))
          p.basename(file.path): file.readAsStringSync(),
  };

  List<FileSystemEntity> uploads() {
    final Directory folder = Directory(
      p.join(elsewhere.path, '.manager-state', 'machine-uploads'),
    );
    return folder.existsSync() ? folder.listSync() : <FileSystemEntity>[];
  }

  test('the other machine resolves the server of a destination', () async {
    final Map<String, Object?> saved = await deployment.configure(
      'lobby',
      instance: 'lobby',
      machine: 'PC',
    );
    expect(saved['machine'], 'pc');
    expect(saved['platform'], 'plugin');
    expect(saved['minecraft'], '26.3');
    expect(saved['path'], plugins().path);
    expect(deployment.destinations(), <Object?>[saved]);
    await expectLater(
      deployment.configure('other', instance: 'missing', machine: 'pc'),
      throwsStateError,
    );
    await expectLater(
      deployment.configure('other', instance: 'lobby', machine: 'ohio'),
      throwsFormatException,
    );
    await expectLater(
      deployment.configure('other', path: '/tmp/jars', machine: 'pc'),
      throwsFormatException,
    );
    expect(deployment.destinations(), hasLength(1));
  });

  test('an answer cannot turn the destination into another one', () async {
    forged = <String, Object?>{
      'name': 'prod',
      'kind': 'directory',
      'path': '/srv/plugins',
      'consumer': 'plugin',
      'platform': 'plugin',
      'minecraft': '26.3',
      'server': 'elsewhere',
    };
    expect(
      await deployment.configure('lobby', instance: 'lobby', machine: 'pc'),
      <String, Object?>{
        'name': 'lobby',
        'kind': 'instance',
        'instance': 'lobby',
        'machine': 'pc',
        'path': '/srv/plugins',
        'consumer': 'plugin',
        'platform': 'plugin',
        'minecraft': '26.3',
        'auto': isA<bool>(),
      },
    );
  });

  test('a delivery installs there and replaces the jar before it', () async {
    await deployment.configure('lobby', instance: 'lobby', machine: 'pc');
    await build('one', 'first');
    final Map<String, Object?> preview = await deployment.deploy(
      'one',
      'lobby',
      preview: true,
    );
    expect(preview['machine'], 'PC');
    expect(preview['path'], plugins().path);
    expect(jarsIn(plugins()), isEmpty);

    final Map<String, Object?> first = await deployment.deploy('one', 'lobby');
    expect(first['runId'], 'one');
    expect(
      projectObject((first['actions']! as List<Object?>).single)['action'],
      'install',
    );
    expect(jarsIn(plugins()), <String, String>{'Iris-one.jar': 'first'});

    await build('two', 'second');
    await deployment.deploy(
      'two',
      'lobby',
      targets: <String>['iris:bukkit'],
      automatic: true,
    );
    expect(jarsIn(plugins()), <String, String>{'Iris-two.jar': 'second'});
    expect(uploads(), isEmpty);
    expect(jarsIn(root), isEmpty);
    for (final MachinePipe pipe in pipes) {
      await pipe.done.timeout(const Duration(seconds: 5));
    }
  });

  test('dropins of the other machine get the jar', () async {
    final Map<String, Object?> saved = await deployment.configure(
      'shared',
      dropins: true,
      platform: 'plugin',
      minecraft: '26.3',
      machine: 'pc',
    );
    expect(p.isWithin(elsewhere.path, saved['path']! as String), isTrue);
    await build('one', 'first');
    await deployment.deploy('one', 'shared');
    expect(jarsIn(Directory(saved['path']! as String)), <String, String>{
      'iris.jar': 'first',
    });
  });

  test('a locked server and an edited jar stop the delivery', () async {
    await deployment.configure('lobby', instance: 'lobby', machine: 'pc');
    await build('one', 'first');
    serverSource.writeAsStringSync('type=paper\nmc=26.3\nlocked=true\n');
    await expectLater(
      deployment.deploy('one', 'lobby'),
      throwsA(
        isA<Object>().having(projectErrorText, 'text', contains('locked')),
      ),
    );
    serverSource.writeAsStringSync('type=paper\nmc=26.3\n');
    await deployment.deploy('one', 'lobby');
    final File jar = File(p.join(plugins().path, 'Iris-one.jar'))
      ..writeAsStringSync('edited there');
    await expectLater(
      deployment.deploy('one', 'lobby'),
      throwsA(
        isA<Object>().having(
          projectErrorText,
          'text',
          contains('changed outside Multiplexor'),
        ),
      ),
    );
    expect(jar.readAsStringSync(), 'edited there');
    expect(uploads(), isEmpty);
  });

  test('an offline machine is named in the failure', () async {
    await deployment.configure('lobby', instance: 'lobby', machine: 'pc');
    await build('one', 'first');
    offline = true;
    await expectLater(
      deployment.deploy('one', 'lobby'),
      throwsA(
        isA<Object>().having(
          projectErrorText,
          'text',
          'PC: Connection refused',
        ),
      ),
    );
    expect(jarsIn(plugins()), isEmpty);
  });
}

class _TestStore extends ProjectStore {
  _TestStore(super.workspace);

  @override
  Directory artifactDirectory(
    String project,
    String target, {
    String source = '',
  }) => Directory(p.join(workspace, 'work', 'artifacts', project, target));
}
