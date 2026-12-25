@TestOn('!windows')
library;

import 'dart:io';

import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/consumer_service.dart';
import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/machines/machine_connection.dart';
import 'package:multiplexor/services/machines/machine_links.dart';
import 'package:multiplexor/services/machines/machine_protocol.dart';
import 'package:multiplexor/services/machines/machine_server.dart';
import 'package:multiplexor/services/machines/machine_setup.dart';
import 'package:multiplexor/services/machines/machine_ssh.dart';
import 'package:multiplexor/services/machines/machine_store.dart';
import 'package:multiplexor/services/manager_context.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_commands.dart';
import '../support/machine_pipe.dart';
import '../support/setup_machine.dart';

const String _denyRcon = 'ufw prepend deny proto tcp to any port 35565:36564';

void main() {
  late Directory root;
  late NewMachine box;
  late MachineStore store;
  late MachineLinks links;
  late int? java;
  late bool outdated;

  setUp(() {
    root = Directory.systemTemp.createTempSync('mx-setup-');
    box = NewMachine(Directory(p.join(root.path, 'box')));
    store = MachineStore(p.join(root.path, 'metadata'));
    java = 25;
    outdated = false;
    links = MachineLinks(
      store,
      ssh: box.ssh(store.knownHosts),
      open: (Machine machine) async {
        if (outdated) throw const MachineOffline('old build');
        return MachinePipe(
          MachineServer(
            consumers: ConsumerService(
              ManagerContext(rootDir: root.path, verbose: false),
            ),
            commandsFor: (ConsumerProfile _) => FakeCommands(),
            handlers: <String, MachineHandler>{
              'tools': (MachineFrame _) async => MachineFrame(<String, Object?>{
                'java': java,
                'java_needed': java == null || java == -1,
                'tmux': true,
                'free': 1 << 40,
              }),
              'java.install': (MachineFrame _) async {
                if (java == -1) throw StateError('No download');
                java = 25;
                return MachineFrame(<String, Object?>{'java': '/java'});
              },
            },
          ),
        );
      },
    );
  });
  tearDown(() async {
    await links.close();
    root.deleteSync(recursive: true);
  });

  Future<Machine> add(
    RecordedSetup view, {
    String user = 'me',
    String? hostKey,
    QuickBuild build = const QuickBuild(),
  }) => MachineSetup(links, view, build: build).add('Ohio box', (
    target: '$user@ohio',
    port: 2222,
    identityFile: null,
  ), hostKey: hostKey);

  test('a new machine gets Multiplexor, Java and tmux', () async {
    java = null;
    box.write('sudo', '');
    final RecordedSetup view = RecordedSetup();
    final Machine machine = await add(view);

    expect(view.questions.single, contains(box.fingerprint));
    expect(view.warnings, isEmpty);
    expect(machine.id, 'ohio-box');
    expect(machine.system, MachineSystem.linux);
    expect(machine.architecture, 'arm64');
    expect(machine.port, 2222);
    expect(machine.root, endsWith('/home/me/Multiplexor'));
    expect(File(machine.executable).statSync().modeString(), 'rwxr-xr-x');
    expect(File('${machine.root}/multiplexor-new').existsSync(), isFalse);
    expect(box.log, <Matcher>[
      contains(' update'),
      contains(' install -y tmux'),
    ]);
    expect(java, 25);
    expect(store.list().single.name, 'Ohio box');
    expect(store.isTrusted('ohio-box'), isTrue);
  });

  test('an untrusted host key leaves nothing behind', () async {
    await expectLater(
      add(RecordedSetup(<bool>[false])),
      throwsA(isA<MachineSetupCancelled>()),
    );
    expect(store.list(), isEmpty);
    expect(store.isTrusted('ohio-box'), isFalse);
    expect(box.log, isEmpty);
  });

  test('a fingerprint given up front replaces the question', () async {
    final RecordedSetup view = RecordedSetup();
    await add(view, hostKey: box.fingerprint);
    expect(view.questions, isEmpty);

    await links.forget('ohio-box');
    store.remove('ohio-box');
    await expectLater(
      add(view, hostKey: 'SHA256:other'),
      throwsA(
        isA<StateError>().having(
          (StateError error) => error.message,
          'message',
          contains(box.fingerprint),
        ),
      ),
    );
    expect(store.list(), isEmpty);
  });

  test('a Multiplexor that is already current stays as it is', () async {
    box.install('me');
    final RecordedSetup view = RecordedSetup();
    final Machine machine = await add(view);
    expect(view.steps, isNot(contains('Installing Multiplexor')));
    expect(File(machine.executable).readAsStringSync(), '#!/bin/sh\n');
  });

  test('another build is replaced', () async {
    box.install('me');
    outdated = true;
    final RecordedSetup view = RecordedSetup();
    // The new build answers once it is in place.
    final Future<Machine> added = add(
      view,
      build: _Current(() {
        outdated = false;
      }),
    );
    final Machine machine = await added;
    expect(view.steps, contains('Installing Multiplexor'));
    expect(File(machine.executable).readAsStringSync(), contains('exit 0'));
  });

  test('root gives way to an account of its own', () async {
    box
      ..write('home/root/.ssh/authorized_keys', 'ssh-ed25519 AAAA me\n')
      ..write('bin/tmux', '');
    final Machine machine = await add(RecordedSetup(), user: 'root');
    expect(machine.target, 'multiplexor@ohio');
    expect(machine.root, endsWith('/home/multiplexor/Multiplexor'));
    expect(box.log, contains(startsWith('useradd -m')));
    final File keys = File(
      p.join(root.path, 'box/home/multiplexor/.ssh/authorized_keys'),
    );
    expect(keys.readAsStringSync(), 'ssh-ed25519 AAAA me\n');
    expect(keys.statSync().modeString(), 'rw-------');
  });

  test('an account that exists keeps the keys it accepts', () async {
    const String older = 'ssh-ed25519 BBBB colleague';
    box
      ..write(
        'home/root/.ssh/authorized_keys',
        'ssh-ed25519 AAAA me\nssh-ed25519 CCCC phone',
      )
      ..write('home/multiplexor/.ssh/authorized_keys', older)
      ..write('bin/tmux', '');
    await add(RecordedSetup(), user: 'root');
    final File keys = File(
      p.join(root.path, 'box/home/multiplexor/.ssh/authorized_keys'),
    );
    expect(keys.readAsLinesSync(), <String>[
      older,
      'ssh-ed25519 AAAA me',
      'ssh-ed25519 CCCC phone',
    ]);
    // Adding the machine once more repeats none of them.
    await links.forget('ohio-box');
    store.remove('ohio-box');
    await add(RecordedSetup(), user: 'root');
    expect(keys.readAsLinesSync(), hasLength(3));
  });

  test('a connection somebody else opened is never shared', () async {
    final MachineSsh ssh = MachineSsh(store.knownHosts);
    expect(
      ssh.arguments('pc', (target: 'pc', port: null, identityFile: null), 'x'),
      containsAllInOrder(<String>[
        '-o',
        'ControlMaster=no',
        '-o',
        'ControlPath=none',
      ]),
    );
    await add(RecordedSetup());
    expect(box.sharedConnections, isEmpty);
  });

  test('a copy to an IPv6 address names the host in brackets', () {
    expect(MachineSsh.copyHost('me@2001:db8::1'), 'me@[2001:db8::1]');
    expect(MachineSsh.copyHost('2001:db8::1'), '[2001:db8::1]');
    expect(MachineSsh.copyHost('me@box'), 'me@box');
  });

  group('the RCON ports of a machine with a public address', () {
    setUp(() {
      box
        ..write('sudo', '')
        ..write('addresses', '10.0.0.4 203.0.113.7\n');
    });
    List<String> firewall() =>
        box.log.where((String line) => line.startsWith('ufw')).toList();

    test('are closed after SSH is allowed', () async {
      final RecordedSetup view = RecordedSetup();
      await add(view);
      expect(view.questions.last, contains('Turn on the firewall'));
      expect(firewall(), <String>[
        'ufw allow 2222/tcp',
        'ufw default allow incoming',
        _denyRcon,
        'ufw --force enable',
      ]);
    });

    test('stay as they are after a no', () async {
      await add(RecordedSetup(<bool>[true, false]));
      expect(firewall(), isEmpty);
    });

    test('need no question while the firewall is on', () async {
      box.write('firewall', 'active\n');
      final RecordedSetup view = RecordedSetup();
      await add(view);
      expect(view.questions, hasLength(1));
      expect(firewall(), <String>[_denyRcon]);
    });

    test('are named with the command when a password is needed', () async {
      File(p.join(root.path, 'box/sudo')).deleteSync();
      final RecordedSetup view = RecordedSetup();
      await add(view);
      expect(firewall(), isEmpty);
      expect(view.warnings, contains(contains('sudo $_denyRcon')));
      expect(view.warnings, contains(contains('sudo apt-get install -y tmux')));
    });
  });

  test('a failed Java download is a warning', () async {
    java = -1;
    final RecordedSetup view = RecordedSetup();
    await add(view);
    expect(view.warnings, contains(startsWith('No download.')));
    expect(store.list(), hasLength(1));
  });

  test('an update adds Java the current build still lacks', () async {
    final Machine machine = await add(RecordedSetup());
    java = null;
    final RecordedSetup view = RecordedSetup();
    await MachineSetup(links, view, build: const QuickBuild()).update(machine);
    expect(java, 25);
    expect(view.steps, isNot(contains('Installing Multiplexor')));
  });

  test('a damaged or broken program is never installed', () async {
    box.write('damage', '');
    await expectLater(
      add(RecordedSetup()),
      throwsA(
        isA<StateError>().having(
          (StateError error) => error.message,
          'message',
          'multiplexor arrived damaged',
        ),
      ),
    );
    File(p.join(root.path, 'box/damage')).deleteSync();
    await expectLater(
      add(RecordedSetup(), build: const QuickBuild(starts: false)),
      throwsStateError,
    );
    expect(store.list(), isEmpty);
    expect(store.isTrusted('ohio-box'), isFalse);
    expect(
      File(
        p.join(root.path, 'box/home/me/Multiplexor/multiplexor'),
      ).existsSync(),
      isFalse,
    );
  });

  test('systems Multiplexor cannot run on are refused', () async {
    box.write('musl', '');
    await expectLater(add(RecordedSetup()), throwsStateError);
    File(p.join(root.path, 'box/musl')).deleteSync();
    box.write('arch', 'riscv64\n');
    await expectLater(add(RecordedSetup()), throwsStateError);
    expect(store.list(), isEmpty);
  });
}

final class _Current extends QuickBuild {
  const _Current(this.built);

  final void Function() built;

  @override
  Future<File> executable(
    MachineSystem system,
    String architecture,
    Directory output,
  ) {
    built();
    return super.executable(system, architecture, output);
  }
}
