import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/machines/machine_commands.dart';
import 'package:multiplexor/services/machines/machine_connection.dart';
import 'package:multiplexor/services/machines/machine_protocol.dart';
import 'package:multiplexor/services/machines/machine_server.dart';
import 'package:multiplexor/services/machines/machine_ssh.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:multiplexor/utils/process_runner.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_commands.dart';
import '../support/machine_pipe.dart';

void main() {
  late Directory root;
  late ConsumerService consumers;
  late FakeCommands fake;
  late List<MachinePipe> pipes;
  late DateTime now;
  late MachineConnection connection;
  late MachineCommands commands;
  Object? refuse;

  setUp(() {
    root = Directory.systemTemp.createTempSync('machine-test-');
    consumers = ConsumerService(
      ManagerContext(rootDir: root.path, verbose: false),
    );
    fake = FakeCommands();
    pipes = <MachinePipe>[];
    now = DateTime(2026);
    refuse = null;
    connection = MachineConnection(
      testMachine(),
      clock: () => now,
      open: (Machine machine) async {
        if (refuse case final Object error) throw error;
        pipes.add(
          MachinePipe(
            MachineServer(
              consumers: consumers,
              commandsFor: (ConsumerProfile profile) => fake,
            ),
          ),
        );
        return pipes.last;
      },
    );
    commands = MachineCommands(
      connection,
      MachineSsh(File(p.join(root.path, 'hosts'))),
      ConsumerProfile.plugin,
    );
  });
  tearDown(() async {
    await connection.close();
    root.deleteSync(recursive: true);
  });

  test('a command returns its output, errors and exit code', () async {
    fake
      ..answer('instance list', 'lobby\nsurvival\n')
      ..fail('runtime start ghost', 'No such server');

    final CapturedResult listed = await commands.capture(<String>[
      'instance',
      'list',
    ]);
    final CapturedResult failed = await commands.capture(<String>[
      'runtime',
      'start',
      'ghost',
    ]);

    expect(listed.stdout, 'lobby\nsurvival\n');
    expect(failed.exitCode, 2);
    expect(failed.stderr, 'No such server');
    expect(connection.state, MachineState.online);
    expect(connection.greeting['root'], root.path);
    expect(pipes, hasLength(1));
  });

  test('a slow command does not hold back the others', () async {
    fake.gates['build paper'] = Completer<void>();
    fake.answer('runtime metrics', 'row');
    final Future<CapturedResult> build = commands.capture(<String>[
      'build',
      'paper',
    ]);

    expect(
      (await commands.capture(<String>['runtime', 'metrics'])).stdout,
      'row',
    );
    expect(fake.finished, <String>['runtime metrics']);

    fake.gates['build paper']!.complete();
    expect((await build).success, isTrue);
  });

  test('typed answers survive the trip', () async {
    fake
      ..software['lobby'] = (type: 'paper', name: 'Paper', version: '26.3 #4')
      ..ports = <int, List<String>>{
        25565: <String>['plugin/lobby'],
      }
      ..freePort = 25570;
    expect(
      (await commands.installedServerSoftware(
        ConsumerProfile.plugin,
        'lobby',
      ))?.version,
      '26.3 #4',
    );
    expect(
      await commands.installedServerSoftware(ConsumerProfile.plugin, 'none'),
      isNull,
    );
    expect(await commands.configuredInstancePorts(), fake.ports);
    expect(await commands.availableInstancePort('lobby'), 25570);
  });

  test('a lost connection fails the waiting command, which still ends over '
      'there', () async {
    fake.gates['instance create'] = Completer<void>();
    final Future<CapturedResult> creating = commands.capture(<String>[
      'instance',
      'create',
    ]);
    await pumpEventQueue();
    pipes.single.cut();

    final CapturedResult result = await creating;
    expect(result.exitCode, 255);
    expect(result.stderr, contains('may still finish there'));
    expect(connection.state, MachineState.offline);
    expect(connection.problem, 'pipe cut');

    fake.gates['instance create']!.complete();
    await pipes.single.done;
    expect(fake.finished, <String>['instance create']);
  });

  test('reconnecting waits longer after every failure', () async {
    refuse = const MachineOffline('No route to host');
    Future<String> attempt() async =>
        (await commands.capture(<String>['instance', 'list'])).stderr;

    expect(await attempt(), 'No route to host');
    refuse = null;
    now = now.add(const Duration(seconds: 1));
    expect(await attempt(), 'No route to host', reason: 'first wait is 2 s');
    expect(pipes, isEmpty);

    refuse = const MachineOffline('No route to host');
    now = now.add(const Duration(seconds: 1));
    await attempt();
    refuse = null;
    now = now.add(const Duration(seconds: 3));
    await attempt();
    expect(pipes, isEmpty, reason: 'second wait is 4 s');
    now = now.add(const Duration(seconds: 1));
    expect(await attempt(), isEmpty);
    expect(connection.state, MachineState.online);

    pipes.single.cut();
    await pumpEventQueue();
    expect(connection.state, MachineState.offline);
    connection.retryNow();
    expect(await attempt(), isEmpty);
    expect(pipes, hasLength(2));
  });

  test('parallel first requests share one connection', () async {
    await Future.wait(<Future<void>>[
      for (int index = 0; index < 5; index++)
        commands.capture(<String>['instance', 'list']),
    ]);
    expect(pipes, hasLength(1));
  });

  test('another protocol blocks every command', () async {
    final StreamController<List<int>> output = StreamController<List<int>>();
    final MachineConnection old = MachineConnection(
      testMachine(),
      open: (Machine machine) async => _Scripted(output.stream),
    );
    output.add(
      utf8.encode(
        'Last login: today\n$machineGreeting'
        '${jsonEncode(<String, Object?>{'protocol': machineProtocol + 1})}\n',
      ),
    );
    await expectLater(
      old.request('capture'),
      throwsA(
        isA<MachineOffline>().having(
          (MachineOffline error) => error.message,
          'message',
          'Multiplexor on PC needs an update',
        ),
      ),
    );
    expect(old.state, MachineState.updateNeeded);
    await output.close();
  });

  test('a silent machine is given up on', () async {
    final StreamController<List<int>> output = StreamController<List<int>>();
    final MachineConnection silent = MachineConnection(
      testMachine(),
      greetingTimeout: const Duration(milliseconds: 20),
      open: (Machine machine) async => _Scripted(output.stream),
    );
    await expectLater(silent.connect(), throwsA(isA<MachineOffline>()));
    expect(silent.problem, 'PC did not answer in time');
    await output.close();
  });

  group('sent files', () {
    test('arrive whole, whatever their size', () async {
      for (final int size in <int>[0, 1, 256 * 1024, 3 * 1024 * 1024 + 7]) {
        final File file = File(p.join(root.path, 'plugin $size.jar'))
          ..writeAsBytesSync(
            List<int>.generate(size, (int index) => index * 31 % 251),
          );
        final String arrived = await commands.place(file.path);
        expect(arrived, isNot(file.path));
        expect(p.basename(arrived), 'plugin $size.jar');
        expect(File(arrived).readAsBytesSync(), file.readAsBytesSync());
      }
    });

    test('are refused when damaged or named like a path', () async {
      final String upload = (await connection.request(
        'upload.open',
        <String, Object?>{'name': 'a.jar', 'size': 3},
      )).value<String>('upload');
      await connection.request('upload.write', <String, Object?>{
        'upload': upload,
        'offset': 0,
      }, Uint8List.fromList(<int>[1, 2, 3]));
      await expectLater(
        connection.request('upload.close', <String, Object?>{
          'upload': upload,
          'sha256': '00',
        }),
        throwsA(isA<MachineFailure>()),
      );
      for (final String name in <String>['../a.jar', r'..\a.jar', '..', '']) {
        await expectLater(
          connection.request('upload.open', <String, Object?>{
            'name': name,
            'size': 1,
          }),
          throwsA(isA<MachineFailure>()),
          reason: name,
        );
      }
    });

    test('left unfinished are deleted with the connection', () async {
      await connection.request('upload.open', <String, Object?>{
        'name': 'a.jar',
        'size': 9,
      });
      pipes.single.cut();
      await pipes.single.done;
      final Directory uploads = Directory(
        p.join(root.path, '.manager-state', 'machine-uploads'),
      );
      expect(uploads.listSync(), isEmpty);
    });
  });

  test('logs are read in pieces and only by server name', () async {
    final File log = File(
      p.join(
        consumers.rootFor(ConsumerProfile.plugin),
        'state',
        'runtime',
        'lobby.log',
      ),
    )..createSync(recursive: true);
    log.writeAsStringSync('first\nsecond\n');
    final Map<String, Object?> lobby = <String, Object?>{
      'profile': 'plugin',
      'instance': 'lobby',
      'console': true,
    };
    final MachineFrame stat = await connection.request(
      'log.stat',
      <String, Object?>{...lobby, 'head': 64},
    );
    expect(stat.value<int>('length'), 13);
    expect(utf8.decode(stat.bytes), 'first\nsecond\n');
    final MachineFrame piece = await connection.request(
      'log.read',
      <String, Object?>{...lobby, 'from': 6, 'count': 6},
    );
    expect(utf8.decode(piece.bytes), 'second');
    expect(
      (await connection.request('log.stat', <String, Object?>{
        ...lobby,
        'instance': 'other',
        'head': 64,
      })).head.containsKey('length'),
      isFalse,
    );
    await expectLater(
      connection.request('log.stat', <String, Object?>{
        ...lobby,
        'instance': '../../x',
        'head': 64,
      }),
      throwsA(isA<MachineFailure>()),
    );
  });
}

final class _Scripted implements MachineChannel {
  _Scripted(this.input);

  @override
  final Stream<List<int>> input;

  @override
  void send(Uint8List bytes) {}

  @override
  Future<String> get problem async => 'closed';

  @override
  Future<void> close() async {}
}
