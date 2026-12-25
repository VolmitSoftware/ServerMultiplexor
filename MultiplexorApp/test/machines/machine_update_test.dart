import 'package:multiplexor/cli/handlers/machine_handler.dart';
import 'package:multiplexor/services/machines/machine.dart';
import 'package:multiplexor/services/machines/machine_connection.dart';
import 'package:test/test.dart';

import '../support/machine_pipe.dart';

void main() {
  test('one machine that is off does not keep the others old', () async {
    final List<String> updated = <String>[];
    Future<void> update(Machine machine) async {
      if (machine.name == 'Ohio') {
        throw const MachineOffline('Ohio: connection timed out');
      }
      updated.add(machine.name);
    }

    final List<Machine> machines = <Machine>[
      for (final String name in <String>['Droplet', 'Ohio', 'PC'])
        testMachine().copyWith(name: name),
    ];
    expect(await updateMachines(machines, update), 1);
    expect(updated, <String>['Droplet', 'PC']);
    expect(await updateMachines(<Machine>[machines.first], update), 0);
  });
}
