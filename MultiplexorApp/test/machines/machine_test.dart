import 'dart:convert';
import 'dart:io';

import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/machines/machine_ssh.dart';
import 'package:multiplexor/services/machines/machine_store.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late MachineStore store;

  Machine machine(
    String name, {
    String? id,
    String target = 'me@host',
    MachineSystem system = MachineSystem.linux,
    int? port,
    String? identityFile,
  }) => Machine(
    id: id ?? Machine.idFor(name, const <String>[]),
    name: name,
    target: target,
    port: port,
    identityFile: identityFile,
    system: system,
    architecture: 'x64',
    root: system == MachineSystem.windows ? r'C:\Multiplexor' : '/srv/mux',
    executable: system == MachineSystem.windows
        ? r'C:\Multiplexor\multiplexor.exe'
        : '/srv/mux/multiplexor',
  );

  setUp(() {
    directory = Directory.systemTemp.createTempSync('machine-store-');
    store = MachineStore(directory.path);
  });
  tearDown(() => directory.deleteSync(recursive: true));

  test('saved machines come back unchanged', () {
    store
      ..save(machine('PC', system: MachineSystem.windows, port: 2222))
      ..save(machine('Ohio box', identityFile: '/keys/ohio'));
    expect(
      store.list().map((Machine item) => jsonEncode(item.toJson())),
      <String>[
        jsonEncode(
          machine('PC', system: MachineSystem.windows, port: 2222).toJson(),
        ),
        jsonEncode(machine('Ohio box', identityFile: '/keys/ohio').toJson()),
      ],
    );
    expect(store.find('ohio BOX')?.id, 'ohio-box');
    expect(store.find('ohio-box')?.name, 'Ohio box');
  });

  test('a renamed machine keeps its ID, a taken name is refused', () {
    store
      ..save(machine('PC'))
      ..save(machine('Droplet'));
    store.save(store.require('pc').copyWith(name: 'Desktop'));
    expect(store.require('Desktop').id, 'pc');
    expect(
      () => store.save(store.require('droplet').copyWith(name: 'desktop')),
      throwsFormatException,
    );
    expect(() => store.require('PC2'), throwsFormatException);
  });

  test('a removed machine takes its pinned key with it', () {
    store
      ..save(machine('PC'))
      ..save(machine('Droplet'))
      ..trust('pc', <String>['ssh-ed25519 AAA'])
      ..trust('droplet', <String>['ssh-ed25519 BBB', 'ssh-rsa CCC']);
    store.remove('pc');
    expect(store.list().single.name, 'Droplet');
    expect(store.isTrusted('pc'), isFalse);
    expect(store.knownHosts.readAsLinesSync(), <String>[
      'multiplexor-droplet ssh-ed25519 BBB',
      'multiplexor-droplet ssh-rsa CCC',
    ]);
  });

  test('IDs stay unique and free of separators', () {
    expect(Machine.idFor('Ohio: Box!', const <String>[]), 'ohio-box');
    expect(Machine.idFor('PC', const <String>['pc', 'pc-2']), 'pc-3');
    expect(Machine.idFor('...', const <String>[]), 'machine');
  });

  test('a login may end in a port', () {
    expect(Machine.parseLogin('me@box'), (
      target: 'me@box',
      port: null,
      identityFile: null,
    ));
    expect(Machine.parseLogin('me@box:2222')?.port, 2222);
    expect(Machine.parseLogin('me@box:2222')?.target, 'me@box');
    expect(Machine.parseLogin('me@[2001:db8::1]:22'), (
      target: 'me@2001:db8::1',
      port: 22,
      identityFile: null,
    ));
    expect(Machine.parseLogin('2001:db8::1')?.port, isNull);
    for (final String login in <String>['box:0', 'box:70000', 'box:x', ':22']) {
      expect(Machine.parseLogin(login), isNull, reason: login);
    }
  });

  test('targets and paths a shell or ssh could misread are refused', () {
    for (final String target in <String>[
      '-oProxyCommand=x',
      'a b',
      'me@-host',
      r'me@$(x)',
      '',
    ]) {
      expect(Machine.isValidTarget(target), isFalse, reason: target);
    }
    for (final String target in <String>[
      'droplet',
      'root@203.0.113.7',
      'me@box.tail1234.ts.net',
      'me@2001:db8::1',
      '2001:db8::1',
    ]) {
      expect(Machine.isValidTarget(target), isTrue, reason: target);
    }
    expect(Machine.isValidTarget('me@box:22'), isFalse);
    // `ssh` takes the brackets for part of the name.
    expect(Machine.isValidTarget('me@[2001:db8::1]'), isFalse);
    for (final String path in <String>['/srv/a b', "/srv/'x", r'/srv/$x']) {
      expect(Machine.isSafeRemotePath(path), isFalse, reason: path);
    }
  });

  group('ssh', () {
    test('never trusts an unknown host and never waits for a password', () {
      final MachineSsh ssh = MachineSsh(store.knownHosts);
      final List<String> arguments = ssh.arguments(
        'pc',
        machine('PC', port: 2222, identityFile: '/keys/pc').address,
        'command',
      );
      expect(arguments, containsAll(<String>['-T', 'BatchMode=yes']));
      expect(arguments, contains('StrictHostKeyChecking=yes'));
      expect(arguments, contains('HostKeyAlias=multiplexor-pc'));
      expect(
        arguments,
        contains('UserKnownHostsFile="${store.knownHosts.path}"'),
      );
      expect(arguments.sublist(arguments.indexOf('-i')), <String>[
        '-i',
        '/keys/pc',
        '-o',
        'IdentitiesOnly=yes',
        '-p',
        '2222',
        'me@host',
        'command',
      ]);
      expect(
        ssh.arguments('pc', machine('PC').address, 'command', terminal: true),
        allOf(contains('-t'), isNot(contains('BatchMode=yes'))),
      );
    });

    test('commands survive a real shell', () async {
      const List<String> sent = <String>[
        '--consumer',
        'plugin',
        'runtime',
        'say',
        r"""it's "quoted" $HOME `x` & | \ ü""",
        '',
      ];
      final File echo = File(p.join(directory.path, 'echo'))
        ..writeAsStringSync('#!/bin/sh\nprintf "%s\\n" "\$@"\n');
      await Process.run('chmod', <String>['+x', echo.path]);
      final Machine local = Machine(
        id: 'here',
        name: 'Here',
        target: 'here',
        system: MachineSystem.linux,
        architecture: 'x64',
        root: '/srv/mux',
        executable: echo.path,
      );
      final ProcessResult result = await Process.run(
        '/bin/sh',
        <String>[
          '-c',
          MachineSsh.multiplexor(local, <String>[
            'exec',
            MachineSsh.encodeArguments(sent),
          ]),
        ],
        environment: <String, String>{'SHELL': '/bin/sh'},
      );
      final List<String> words = LineSplitter.split(
        result.stdout as String,
      ).toList();
      expect(words.take(3), <String>['--root', '/srv/mux', 'exec']);
      expect(MachineSsh.decodeArguments(words.last), sent);
    }, testOn: 'posix');

    test('failures read like sentences', () {
      const String pc = 'PC';
      expect(
        MachineSsh.explain(
          pc,
          255,
          'ssh: connect to host pc port 22: Connection refused\n',
        ),
        'connect to host pc port 22: Connection refused',
      );
      expect(
        MachineSsh.explain(pc, 255, 'me@pc: Permission denied (publickey).'),
        'PC refused the SSH login',
      );
      expect(
        MachineSsh.explain(pc, 255, 'Host key verification failed.'),
        'The host key of PC changed',
      );
      expect(
        MachineSsh.explain(pc, 127, 'sh: 1: exec: x: not found'),
        'Multiplexor is missing on PC',
      );
      expect(MachineSsh.explain(pc, 0, ''), 'PC closed the connection');
    });
  });
}
