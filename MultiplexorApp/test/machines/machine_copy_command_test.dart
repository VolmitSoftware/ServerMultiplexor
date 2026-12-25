import 'dart:io';

import 'package:multiplexor/cli/handlers/machine_handler.dart';
import 'package:multiplexor/cli/local_command.dart';
import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/machines/machine_store.dart';
import 'package:test/test.dart';

import '../support/machine_pipe.dart';

void main() {
  test('a server is named with or without its machine and platform', () {
    final Directory root = Directory.systemTemp.createTempSync('copy-command-');
    addTearDown(() => root.deleteSync(recursive: true));
    final MachineStore store = MachineStore(root.path)..save(testMachine());
    String parse(String text) =>
        '${parseServer(text, store, ConsumerProfile.fabric)}';
    expect(parse('lobby'), 'fabric/lobby');
    expect(parse('plugin/lobby'), 'plugin/lobby');
    expect(parse('local:lobby'), 'fabric/lobby');
    expect(parse('PC:lobby'), 'pc:fabric/lobby');
    expect(parse('pc:plugin/lobby'), 'pc:plugin/lobby');
    for (final String wrong in <String>[
      'mac:lobby',
      'pc:other/lobby',
      'pc:',
      '../lobby',
    ]) {
      expect(() => parse(wrong), throwsA(anything), reason: wrong);
    }
  });

  test('the command takes one server', () {
    expect(
      LocalCommand.parse(<String>[
        'machine',
        'copy',
        'lobby',
        '--to',
        'pc',
        '--as',
        'hub',
      ]).arguments,
      <String>['machine', 'copy', 'lobby', '--to', 'pc', '--as', 'hub'],
    );
    expect(
      () => LocalCommand.parse(<String>['machine', 'copy', 'a', 'b']),
      throwsFormatException,
    );
    expect(
      () => LocalCommand.parse(<String>['machine', 'copy']),
      throwsFormatException,
    );
  });
}
