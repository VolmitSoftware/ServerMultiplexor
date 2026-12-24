import 'dart:async';

import 'package:multiplexor/services/projects/project_admission.dart';
import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_host.dart';
import 'package:test/test.dart';

ProjectBuildLimits automatic(
  int cores, {
  ProjectMode mode = ProjectMode.auto,
}) => ProjectBuildLimits(
  auto: true,
  mode: mode,
  jobs: cores,
  workers: cores,
  memoryMiB: 131072,
);

/// A queue on a simulated machine whose clock only moves with [advance].
class Machine {
  Machine({this.cores = 18, ProjectBuildLimits? limits, double? serverTps})
    : policy = limits ?? automatic(cores) {
    tps = serverTps;
    admission = ProjectAdmission(
      () => policy,
      probe: (Set<int> roots) async => ProjectHostSample(
        cores,
        131072,
        available,
        pressure,
        100 * (busy + other) / cores,
        <int, int>{for (final int pid in roots) pid: resident[pid] ?? 0},
        buildCores: busy,
        treeCores: <int, double>{
          for (final int pid in roots) pid: used[pid] ?? 0,
        },
        load: load,
        thermal: thermal,
      ),
      serverTps: () => tps,
      elapsed: () => now,
    );
  }

  final int cores;
  ProjectBuildLimits policy;
  late final ProjectAdmission admission;
  Duration now = Duration.zero;
  double busy = 0;
  double other = 0;
  double? load = 1;
  double? tps;
  bool pressure = false;
  int thermal = 0;
  int available = 110000;
  final Map<int, int> resident = <int, int>{};
  final Map<int, double> used = <int, double>{};
  final Map<String, ProjectAllocation> open = <String, ProjectAllocation>{};
  final Map<String, Completer<void>> _stops = <String, Completer<void>>{};
  final Set<String> paused = <String>{};
  final Map<String, String> waits = <String, String>{};
  final List<Future<void>> _jobs = <Future<void>>[];

  Map<String, int> get grants => <String, int>{
    for (final MapEntry<String, ProjectAllocation> entry in open.entries)
      entry.key: entry.value.workers,
  };
  int get granted => grants.values.fold(0, (int sum, int next) => sum + next);

  void submit(
    String key, {
    String run = 'run',
    int? cores,
    int? memoryMiB,
    int heapScale = 1,
    int priority = 0,
    ProjectBuildLimits? ceiling,
    bool pausable = true,
  }) {
    _jobs.add(
      admission.run<void>(
        run: run,
        key: key,
        ceiling: ceiling ?? policy,
        cores: cores,
        memoryMiB: memoryMiB,
        heapScale: heapScale,
        priority: Duration(seconds: priority),
        onWait: (String reason) => waits[key] = reason,
        onPause: pausable
            ? (bool value) => value ? paused.add(key) : paused.remove(key)
            : null,
        build: (ProjectAllocation allocation) async {
          open[key] = allocation;
          waits.remove(key);
          await (_stops[key] = Completer<void>()).future;
          open.remove(key);
          paused.remove(key);
        },
      ),
    );
  }

  Future<void> settle() async {
    admission.wake();
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }

  /// Moves the clock in the two-second steps of the real queue.
  Future<void> advance(int seconds) async {
    for (int passed = 0; passed < seconds; passed += 2) {
      now += const Duration(seconds: 2);
      await settle();
    }
  }

  Future<void> finish(String key) async {
    _stops[key]!.complete();
    await settle();
  }

  Future<void> close() async {
    while (open.isNotEmpty) {
      for (final String key in open.keys.toList()) {
        await finish(key);
      }
      busy = 0;
      other = 0;
      load = 0;
      pressure = false;
      thermal = 0;
      now += const Duration(minutes: 1);
      await settle();
    }
    await Future.wait(_jobs);
  }
}

void main() {
  group('how many builds open', () {
    test('a long queue never reserves more than the free cores', () async {
      for (final (int cores, int builds) in <(int, int)>[
        (4, 1),
        (8, 2),
        (18, 3),
        (36, 5),
      ]) {
        final Machine machine = Machine(cores: cores);
        for (int index = 0; index < 30; index++) {
          machine.submit('t$index');
        }
        await machine.settle();
        expect(machine.open, hasLength(builds), reason: '$cores cores');
        expect(machine.granted, cores - 1, reason: '$cores cores');
        expect(
          machine.waits['t29'],
          'waiting for cores',
          reason: '$cores cores',
        );
        // A saturated machine stays at this number however long it runs.
        machine
          ..busy = cores - 1
          ..load = cores.toDouble();
        await machine.advance(120);
        expect(machine.open, hasLength(builds), reason: '$cores cores');
        await machine.close();
      }
    });

    test('a finished build makes room for the next one', () async {
      final Machine machine = Machine();
      for (int index = 0; index < 5; index++) {
        machine.submit('t$index');
      }
      await machine.settle();
      machine.busy = 17;
      expect(machine.open.keys, <String>['t0', 't1', 't2']);
      await machine.finish('t1');
      expect(machine.open.keys, <String>['t0', 't2', 't3']);
      await machine.close();
    });

    test('a single build gets every free core', () async {
      final Machine machine = Machine()..submit('only');
      await machine.settle();
      expect(machine.grants, <String, int>{'only': 17});
      await machine.close();
    });

    test('measured builds only reserve what they use', () async {
      final Machine machine = Machine();
      machine
        ..submit('wide', cores: 9)
        ..submit('narrow', cores: 2)
        ..submit('small', cores: 2)
        ..submit('medium', cores: 4)
        ..submit('later', cores: 3);
      await machine.settle();
      expect(machine.grants, <String, int>{
        'wide': 9,
        'narrow': 2,
        'small': 2,
        'medium': 4,
      });
      await machine.close();
    });

    test('a wide build waits for its cores instead of starting thin', () async {
      final Machine machine = Machine()
        ..submit('first', cores: 9)
        ..submit('second', cores: 6)
        ..submit('third', cores: 6);
      await machine.settle();
      expect(machine.open.keys, <String>['first', 'second']);
      machine.busy = 17;
      await machine.finish('second');
      expect(machine.grants['third'], 7);
      await machine.close();
    });

    test('other programs lower the budget but never the width', () async {
      final Machine machine = Machine()..other = 12;
      machine
        ..submit('first')
        ..submit('second');
      await machine.settle();
      expect(machine.grants, <String, int>{'first': 5});
      expect(machine.waits['second'], 'waiting for other programs');
      machine
        ..busy = 5
        ..other = 0;
      await machine.advance(12);
      expect(machine.grants['second'], greaterThanOrEqualTo(5));
      await machine.close();
    });

    test(
      'a lone build shares its cores once it is shown to leave them',
      () async {
        final Machine machine = Machine()..submit('first');
        await machine.settle();
        machine.open['first']!.pid = 7;
        machine
          ..used[7] = 2
          ..busy = 2;
        await machine.advance(10);
        machine.submit('second', run: 'other');
        await machine.settle();
        expect(machine.open.keys, <String>['first']);
        await machine.advance(24);
        expect(machine.open.keys, <String>['first', 'second']);
        expect(machine.grants['second'], greaterThanOrEqualTo(5));
        await machine.close();
      },
    );
  });

  group('builds that arrive together', () {
    test('a known build leaves the rest of the cores to others', () async {
      final Machine machine = Machine()..submit('first', cores: 4);
      await machine.settle();
      expect(machine.grants, <String, int>{'first': 17});
      machine.submit('second', cores: 5);
      await machine.settle();
      expect(machine.grants, <String, int>{'first': 17, 'second': 5});
      await machine.close();
    });

    test('nothing starts until all of them are known', () async {
      final Machine machine = Machine();
      final List<Completer<bool>> checks = <Completer<bool>>[
        Completer<bool>(),
        Completer<bool>(),
      ];
      for (int index = 0; index < 2; index++) {
        unawaited(
          machine.admission.check(() => checks[index].future).then((
            bool reused,
          ) {
            if (!reused) machine.submit('t$index');
          }),
        );
      }
      checks[0].complete(false);
      await machine.settle();
      expect(machine.open, isEmpty);
      checks[1].complete(false);
      await machine.settle();
      expect(machine.grants, <String, int>{'t0': 8, 't1': 9});
      await machine.close();
    });

    test('a slow check holds nobody back for long', () async {
      final Machine machine = Machine();
      final Completer<bool> check = Completer<bool>();
      unawaited(machine.admission.check(() => check.future));
      machine.submit('ready');
      await machine.settle();
      expect(machine.open, isEmpty);
      await machine.advance(6);
      expect(machine.open, hasLength(1));
      check.complete(true);
      await machine.close();
    });
  });

  group('spare cores', () {
    test('idle cores admit one more build at a time', () async {
      final Machine machine = Machine();
      for (int index = 0; index < 10; index++) {
        machine.submit('t$index');
      }
      await machine.settle();
      for (final MapEntry<String, ProjectAllocation> entry
          in machine.open.entries) {
        entry.value.pid = int.parse(entry.key.substring(1)) + 1;
        machine.used[entry.value.pid!] = 5;
      }
      machine.busy = 4;
      await machine.advance(20);
      expect(machine.open, hasLength(3), reason: 'the last start settles');
      await machine.advance(14);
      expect(machine.open, hasLength(4));
      await machine.advance(20);
      expect(machine.open, hasLength(4), reason: 'one at a time');
      await machine.advance(400);
      expect(
        machine.granted,
        lessThanOrEqualTo(26),
        reason: 'idle cores never add more than half the budget',
      );
      await machine.close();
    });

    test(
      'a long run queue counts as busy even when the CPU looks idle',
      () async {
        final Machine machine = Machine()
          ..busy = 4
          ..load = 60;
        for (int index = 0; index < 10; index++) {
          machine.submit('t$index');
        }
        await machine.advance(300);
        expect(machine.open, hasLength(3));
        await machine.close();
      },
    );
  });

  group('a crowded machine', () {
    Future<Machine> full() async {
      final Machine machine = Machine();
      for (int index = 0; index < 5; index++) {
        machine.submit('t$index', cores: 5);
      }
      await machine.settle();
      machine
        ..busy = 16
        ..load = 17;
      await machine.advance(12);
      expect(machine.open.keys, <String>['t0', 't1', 't2']);
      expect(machine.paused, isEmpty);
      return machine;
    }

    test('pauses the newest builds one by one and keeps the oldest', () async {
      final Machine machine = await full();
      machine
        ..busy = 6
        ..other = 12
        ..load = 40;
      await machine.advance(14);
      expect(machine.paused, <String>{'t2'});
      expect(machine.admission.snapshot['paused'], <String>['t2']);
      await machine.advance(12);
      expect(machine.paused, <String>{'t2', 't1'});
      await machine.advance(60);
      expect(machine.paused, <String>{'t2', 't1'});
      expect(machine.open, hasLength(3), reason: 'nothing new opens');
      machine
        ..busy = 5
        ..other = 0
        ..load = 8;
      await machine.advance(14);
      expect(machine.paused, <String>{'t2'}, reason: 'the older one resumes');
      await machine.advance(12);
      expect(machine.paused, isEmpty);
      await machine.close();
    });

    test('what cannot pause is never counted as paused', () async {
      final Machine machine = Machine();
      for (final String key in <String>['a', 'b', 'c']) {
        machine.submit(key, cores: 2, pausable: key == 'a');
      }
      await machine.settle();
      expect(machine.open, hasLength(3));
      machine
        ..busy = 1
        ..other = 17
        ..load = 40;
      await machine.advance(60);
      expect(machine.admission.snapshot['paused'], isEmpty);
      expect(machine.admission.snapshot['reason'], isNull);
      await machine.close();
    });

    test('a paused build continues when it is the oldest one left', () async {
      final Machine machine = await full();
      machine
        ..busy = 6
        ..other = 12
        ..load = 40;
      await machine.advance(30);
      expect(machine.paused, <String>{'t2', 't1'});
      await machine.finish('t0');
      expect(machine.paused, <String>{'t2'});
      await machine.close();
    });

    test('full use by its own builds is not a reason to pause', () async {
      final Machine machine = await full();
      machine
        ..busy = 18
        ..load = 40;
      await machine.advance(60);
      expect(machine.paused, isEmpty);
      await machine.close();
    });

    test(
      'slow servers pause builds, but not for longer than a minute',
      () async {
        final Machine machine = await full();
        machine.tps = 12;
        await machine.advance(30);
        expect(machine.paused, <String>{'t2', 't1'});
        expect(machine.admission.snapshot['reason'], 'low server TPS');
        await machine.advance(80);
        expect(
          machine.paused,
          isEmpty,
          reason: 'the builds were not what slowed the servers',
        );
        machine.tps = 20;
        await machine.advance(4);
        machine.tps = 12;
        await machine.advance(12);
        expect(machine.paused, isNotEmpty, reason: 'recovery arms it again');
        await machine.close();
      },
    );

    test('memory pressure and heat pause builds and stop new ones', () async {
      for (final bool heat in <bool>[true, false]) {
        final Machine machine = await full();
        machine
          ..thermal = heat ? 2 : 0
          ..pressure = !heat;
        await machine.advance(30);
        expect(machine.paused, <String>{'t2', 't1'});
        await machine.finish('t0');
        await machine.finish('t1');
        await machine.advance(4);
        expect(machine.open.keys, <String>['t2']);
        await machine.close();
      }
    });
  });

  group('modes and manual limits', () {
    test('quiet mode works on one build with one core', () async {
      final Machine machine = Machine();
      for (int index = 0; index < 5; index++) {
        machine.submit('t$index');
      }
      await machine.settle();
      machine.policy = automatic(18, mode: ProjectMode.quiet);
      await machine.settle();
      expect(machine.paused, <String>{'t2', 't1'});
      await machine.finish('t0');
      await machine.finish('t1');
      expect(machine.open.keys, <String>['t2']);
      expect(machine.paused, isEmpty);
      await machine.finish('t2');
      expect(machine.grants, <String, int>{'t3': 1});
      await machine.close();
    });

    test('hold starts nothing and lets open builds finish', () async {
      final Machine machine = Machine();
      for (int index = 0; index < 5; index++) {
        machine.submit('t$index');
      }
      await machine.settle();
      machine.policy = automatic(18, mode: ProjectMode.hold);
      await machine.finish('t0');
      await machine.advance(40);
      expect(machine.open.keys, <String>['t1', 't2']);
      expect(machine.paused, isEmpty);
      expect(machine.waits['t3'], 'new builds on hold');
      machine.policy = automatic(18);
      await machine.close();
    });

    test('a manual worker limit holds while the machine is idle', () async {
      final ProjectBuildLimits limits = ProjectBuildLimits(
        jobs: 8,
        workers: 4,
        memoryMiB: 65536,
      );
      final Machine machine = Machine(limits: limits);
      for (int index = 0; index < 4; index++) {
        machine.submit('t$index', cores: 4);
      }
      await machine.advance(120);
      expect(machine.grants, <String, int>{'t0': 4});
      expect(machine.waits['t1'], 'manual limit');
      await machine.close();
    });

    test('a limit on one run leaves the others alone', () async {
      final Machine machine = Machine();
      final ProjectBuildLimits one = ProjectBuildLimits(
        jobs: 1,
        workers: 18,
        memoryMiB: 131072,
      );
      machine
        ..submit('a', run: 'limited', ceiling: one)
        ..submit('b', run: 'limited', ceiling: one)
        ..submit('c', run: 'free');
      await machine.settle();
      expect(machine.open.keys, <String>['a', 'c']);
      expect(machine.waits['b'], 'manual limit');
      await machine.close();
    });

    test('a manual memory limit bounds every heap together', () async {
      final ProjectBuildLimits limits = ProjectBuildLimits(
        jobs: 4,
        workers: 8,
        memoryMiB: 8192,
      );
      final Machine machine = Machine(limits: limits)
        ..submit('a', cores: 4, memoryMiB: 3000)
        ..submit('b', cores: 4, memoryMiB: 3000);
      await machine.settle();
      expect(machine.open, hasLength(2));
      expect(
        machine.open.values.fold(
          0,
          (int sum, ProjectAllocation next) => sum + next.heapMiB,
        ),
        lessThanOrEqualTo(8192),
      );
      await machine.close();
    });
  });

  group('order', () {
    test('runs take turns, the longest path in a run goes first', () async {
      final Machine machine = Machine(cores: 6);
      machine
        ..submit('a-short', run: 'a', priority: 1, cores: 5)
        ..submit('a-long', run: 'a', priority: 9, cores: 5)
        ..submit('b', run: 'b', cores: 5);
      await machine.settle();
      machine.busy = 6;
      expect(machine.open.keys, <String>['a-long']);
      await machine.finish('a-long');
      expect(machine.open.keys, <String>['b']);
      await machine.finish('b');
      expect(machine.open.keys, <String>['a-short']);
      await machine.close();
    });

    test('one workspace never runs twice', () async {
      final Machine machine = Machine()
        ..submit('same', run: 'a')
        ..submit('same', run: 'b');
      await machine.settle();
      expect(machine.open, hasLength(1));
      expect(machine.admission.snapshot['waiting'], <String, int>{
        'workspace in use': 1,
      });
      await machine.close();
    });

    test('a cancelled build leaves the queue', () async {
      final Machine machine = Machine()..pressure = true;
      bool cancelled = false;
      final Future<void> waiting = machine.admission.run<void>(
        run: 'run',
        key: 'a',
        ceiling: machine.policy,
        cancelled: () => cancelled,
        build: (ProjectAllocation _) async {},
      );
      await machine.settle();
      cancelled = true;
      machine.admission.wake();
      await expectLater(waiting, throwsStateError);
    });
  });

  group('memory', () {
    test('builds wait until their usual memory is free', () async {
      final Machine machine = Machine()
        ..available = 12000
        ..submit('a', cores: 4, memoryMiB: 6000)
        ..submit('b', cores: 4, memoryMiB: 6000);
      await machine.settle();
      expect(machine.open.keys, <String>['a']);
      expect(machine.waits['b'], 'waiting for memory');
      machine.available = 24000;
      await machine.advance(2);
      expect(machine.open.keys, <String>['a', 'b']);
      await machine.close();
    });

    test('memory in use is not reserved twice', () async {
      final Machine machine = Machine()
        ..available = 14000
        ..submit('a', cores: 4, memoryMiB: 6000)
        ..submit('b', cores: 4, memoryMiB: 6000);
      await machine.settle();
      expect(machine.open.keys, <String>['a']);
      machine.open['a']!.pid = 5;
      machine
        ..resident[5] = 6000
        ..available = 8100;
      await machine.advance(2);
      expect(machine.open.keys, <String>['a', 'b']);
      await machine.close();
    });

    test('a build bigger than the machine still gets its turn', () async {
      final Machine machine = Machine()
        ..submit('huge', memoryMiB: 500000)
        ..submit('next');
      await machine.settle();
      expect(machine.open.keys, <String>['huge']);
      await machine.close();
    });

    test('small builds start beside one that waits for memory', () async {
      final Machine machine = Machine()..available = 32768 + 2048;
      machine.submit('active', cores: 2, memoryMiB: 16384);
      await machine.settle();
      machine.open['active']!.pid = 1;
      machine.used[1] = 1;
      machine.submit('large', run: 'active', cores: 2, memoryMiB: 24576);
      await machine.advance(40);
      expect(machine.open.keys, <String>['active']);
      machine.submit('small', cores: 2, memoryMiB: 4096);
      await machine.settle();
      expect(machine.open.keys, <String>['active', 'small']);
      machine.submit('medium', cores: 2, memoryMiB: 8192);
      await machine.settle();
      expect(machine.open.keys, <String>['active', 'small']);
      expect(machine.waits['medium'], 'waiting for memory');
      await machine.finish('active');
      expect(machine.open.keys, <String>['small', 'large']);
      await machine.finish('large');
      expect(machine.open.keys, <String>['small', 'medium']);
      await machine.close();
    });
  });

  group('what a build is given', () {
    test('heaps come from the machine, not from the project', () {
      final ProjectAllocation allocation = ProjectAllocation(5, 40000);
      expect(allocation.daemonHeapMiB, 6144);
      expect(allocation.testForks, 5);
      expect(allocation.forkHeapMiB, 4096);
      final ProjectAllocation small = ProjectAllocation(4, 4096);
      expect(small.heapMiB, lessThanOrEqualTo(4096));
      expect(small.testForks, 2);
    });

    test('running out of memory doubles the heaps until nothing is left', () {
      final ProjectAllocation allocation = ProjectAllocation(5, 40000);
      expect(allocation.grow(), isTrue);
      expect(allocation.daemonHeapMiB, 12288);
      expect(allocation.testForks, 2);
      expect(allocation.forkHeapMiB, 8192);
      expect(allocation.toJson()['heapScale'], 2);
      final ProjectAllocation tight = ProjectAllocation(1, 1536);
      expect(tight.grow(), isFalse);
      expect(tight.toJson()['heapScale'], 1);
    });

    test('Gradle settings of a project keep only what is no resource', () {
      final List<String>
      arguments = ProjectAllocation(4, 40000).gradleArguments(
        projectJvm:
            '-Xmx12g -Xms1g -Xss4m -XX:MaxMetaspaceSize=1g '
            '-XX:ActiveProcessorCount=32 -XX:+UseParallelGC '
            '--add-opens java.base/java.lang=ALL-UNNAMED -Dfile.encoding=UTF-8',
      );
      expect(arguments, contains('--max-workers=4'));
      expect(arguments, contains('--parallel'));
      final String jvm = arguments.singleWhere(
        (String argument) => argument.startsWith('-Dorg.gradle.jvmargs='),
      );
      expect(
        jvm,
        startsWith(
          '-Dorg.gradle.jvmargs=--add-opens java.base/java.lang=ALL-UNNAMED '
          '-Dfile.encoding=UTF-8 ',
        ),
      );
      expect(jvm, contains('-Xmx6144m'));
      expect(jvm, contains('-XX:ActiveProcessorCount=4'));
      for (final String setting in <String>[
        '-Xmx12g',
        '-Xms1g',
        '-Xss4m',
        '=1g',
        '=32',
        'UseParallelGC',
      ]) {
        expect(jvm, isNot(contains(setting)));
      }
      // Nested Gradle builds read the property instead of the system property.
      expect(
        arguments,
        contains(jvm.replaceFirst('-Dorg.gradle', '-Porg.gradle')),
      );
      expect(
        ProjectAllocation(1, 4096).gradleArguments(),
        contains('--no-parallel'),
      );
    });

    test('a target cannot pass resource arguments', () {
      expect(
        projectTargetArguments(<String>[
          '-PmultiplexorSandbox=true',
          '--max-workers=32',
          '--max-workers',
          '32',
          '--parallel',
          '--no-parallel',
          '--priority=low',
          '-Dorg.gradle.jvmargs=-Xmx12g',
          '-Porg.gradle.jvmargs=-Xmx12g',
          '-Dorg.gradle.workers.max=32',
          '-Dorg.gradle.parallel=false',
          '-Pkotlin.compiler.execution.strategy=daemon',
          '-Pkotlin.daemon.jvmargs=-Xmx4g',
          '-Pname=value',
        ]),
        <String>['-PmultiplexorSandbox=true', '-Pname=value'],
      );
    });

    test('a build remembers the cores and memory it used', () async {
      final Machine machine = Machine()..submit('a');
      await machine.settle();
      final ProjectAllocation allocation = machine.open['a']!..pid = 3;
      for (final (double cores, int memory) in <(double, int)>[
        (1, 900),
        (2, 1500),
        (3, 3000),
        (4, 2500),
        (9, 2000),
      ]) {
        machine
          ..used[3] = cores
          ..resident[3] = memory;
        await machine.advance(2);
      }
      expect(allocation.peakMemoryMiB, 3000);
      expect(allocation.typicalCores, 4);
      await machine.close();
    });
  });
}
