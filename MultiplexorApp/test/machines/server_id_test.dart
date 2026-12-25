import 'package:multiplexor/models/consumer_profile.dart';
import 'package:multiplexor/services/machines/server_id.dart';
import 'package:test/test.dart';

void main() {
  test('a server on this computer has no machine in its ID', () {
    final ServerId id = ServerId.tryParse('plugin/lobby')!;

    expect(id, const ServerId(ConsumerProfile.plugin, 'lobby'));
    expect(id.machine, isNull);
    expect('$id', 'plugin/lobby');
  });

  test('a server on another machine carries the machine first', () {
    final ServerId id = ServerId.tryParse('ohio-box:fabric/my.server_1')!;

    expect(id.machine, 'ohio-box');
    expect(id.profile, ConsumerProfile.fabric);
    expect(id.name, 'my.server_1');
    expect('$id', 'ohio-box:fabric/my.server_1');
  });

  test('every ID survives being written and read again', () {
    for (final String? machine in <String?>[null, 'pc', 'a-1']) {
      for (final ConsumerProfile profile in ConsumerProfile.values) {
        for (final String name in <String>['a', 'a.b', 'a_b-1', '26.3']) {
          final ServerId id = ServerId(profile, name, machine: machine);
          expect(ServerId.tryParse('$id'), id);
        }
      }
    }
  });

  test('a folder somebody named by hand here still has an ID', () {
    expect(ServerId.tryParse('plugin/my server')?.name, 'my server');
    expect(ServerId.tryParse('pc:plugin/my server'), isNull);
    for (final String name in <String>['..', '.', r'a\b', 'a\nb']) {
      expect(ServerId.tryParse('plugin/$name'), isNull, reason: name);
    }
  });

  test('anything else is not a server ID', () {
    for (final String value in <String>[
      '',
      'lobby',
      'plugin/',
      '/lobby',
      'paper/lobby',
      'plugin/a/b',
      'pc:lobby',
      ':plugin/lobby',
      'PC box:plugin/lobby',
      'pc:plugin/',
      'pc:plugin/a:b',
      'group:new:plugin',
    ]) {
      expect(ServerId.tryParse(value), isNull, reason: value);
    }
  });
}
