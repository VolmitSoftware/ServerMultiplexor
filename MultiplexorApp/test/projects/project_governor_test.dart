import 'dart:async';
import 'dart:io';

import 'package:multiplexor/services/projects/project_admission.dart';
import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_governor.dart';
import 'package:multiplexor/services/projects/project_host.dart';
import 'package:test/test.dart';

ProjectBuildLimits limits([ProjectMode mode = ProjectMode.auto]) =>
    ProjectBuildLimits(
      jobs: 1,
      workers: 2,
      memoryMiB: 2048,
      mode: mode,
      auto: true,
    );
const normal = ProjectHostSample(
  8,
  16384,
  10000,
  false,
  100,
  {},
  buildCores: 8,
);
const pressure = ProjectHostSample(
  8,
  16384,
  10000,
  true,
  100,
  {},
  buildCores: 8,
);

void main() {
  test(
    'the local host probe reports usable telemetry for an owned process',
    () async {
      final probe = ProjectHostProbe();
      await probe.sample({pid});
      final sample = await probe.sample({pid});
      expect(sample.cores, greaterThan(0));
      expect(sample.thermal, inInclusiveRange(0, 3));
      if (Platform.isMacOS || Platform.isLinux) {
        expect(sample.buildCores, isNotNull);
        expect(sample.residentMiB[pid], greaterThan(0));
      }
    },
  );

  test('CPU time parser accepts BSD and Linux ps output', () {
    expect(projectCpuMillis('4:12.34'), 252340);
    expect(projectCpuMillis('01:02:03'), 3723000);
    expect(projectCpuMillis('1-01:02:03'), 90123000);
    expect(projectCpuMillis('?'), isNull);
  });

  test(
    'automatic mode discards obsolete numeric ceilings on load and save',
    () {
      for (final mode in ProjectMode.values) {
        final migrated = ProjectBuildLimits.fromJson({
          'schema': 1,
          'auto': true,
          'capped': true,
          'mode': mode.name,
          'jobs': 1,
          'workers': 2,
          'memoryMiB': 2048,
          'cacheGiB': 55,
        });
        final host = ProjectBuildLimits.defaults();
        expect(migrated.hasCeilings, isFalse);
        expect(migrated.workers, host.workers);
        expect(migrated.jobs, host.jobs);
        expect(migrated.memoryMiB, host.memoryMiB);
        expect(migrated.toSettings(), {
          'schema': 1,
          'auto': true,
          'cacheGiB': 55,
          if (mode != ProjectMode.auto) 'mode': mode.name,
        });
      }
      expect(() => ProjectMode.parse('bad'), throwsFormatException);
    },
  );

  test('high build CPU alone does not reduce capacity', () {
    final governor = ProjectGovernor();
    const busy = ProjectHostSample(
      8,
      16384,
      10000,
      false,
      100,
      {},
      buildCores: 1,
    );
    for (final host in [normal, normal, busy]) {
      governor.observe(host);
      governor.decide(host, limits(), Duration.zero);
      expect(governor.nextWorkers, 2);
    }
    governor.observe(busy);
    governor.decide(busy, limits(), const Duration(seconds: 2));
    expect(governor.nextWorkers, 1);
    expect(governor.reason, 'other CPU load');
    governor.observe(normal);
    for (final second in [4, 4, 4, 6, 12, 13, 14]) {
      governor.decide(normal, limits(), Duration(seconds: second));
      expect(governor.nextWorkers, second < 6 ? 1 : 2);
    }
  });

  test('a brief load spike releases spare cores within two samples', () {
    final g = ProjectGovernor();
    final host = ProjectBuildLimits(
      auto: true,
      jobs: 8,
      workers: 8,
      memoryMiB: 16384,
    );
    const burst = ProjectHostSample(
      8,
      16384,
      10000,
      false,
      100,
      {},
      buildCores: 0,
    );
    g.observe(burst);
    g.observe(burst);
    g.decide(burst, host, Duration.zero);
    expect(g.nextWorkers, 1);
    g.observe(normal);
    for (final seconds in [2, 4, 6, 8]) {
      g.decide(normal, host, Duration(seconds: seconds));
      expect(g.nextWorkers, {2: 1, 4: 5, 6: 7, 8: 8}[seconds]);
    }
  });

  test('pressure pauses task admission then allows one draining task', () {
    final governor = ProjectGovernor();
    for (final second in [0, 15, 29, 30, 40]) {
      governor.decide(pressure, limits(), Duration(seconds: second));
      expect(governor.canLend, isFalse);
      expect(governor.nextWorkers, 0);
      expect(governor.taskSlots, second < 30 ? 0 : 1);
    }
    governor.decide(normal, limits(), const Duration(seconds: 41));
    expect(governor.nextWorkers, 1);
    expect(governor.reason, 'recovering');
    expect(governor.canLend, isFalse);
  });

  test('hold only stops new targets, quiet limits subsequent tasks', () {
    final governor = ProjectGovernor();
    governor.decide(normal, limits(ProjectMode.hold), Duration.zero);
    expect(governor.canLend, isFalse);
    expect(governor.nextWorkers, 0);
    expect(governor.taskSlots, 2);
    governor.decide(normal, limits(ProjectMode.quiet), Duration.zero);
    expect(governor.canLend, isFalse);
    expect(governor.nextWorkers, 1);
    expect(governor.taskSlots, 1);
  });

  test('slow servers use hysteresis, missing readings expire', () {
    final g = ProjectGovernor();
    g.decide(normal, limits(), Duration.zero, serverTps: 18.9);
    expect(g.canLend, isFalse);
    expect(g.taskSlots, 1);
    g.decide(normal, limits(), const Duration(seconds: 5), serverTps: 19.2);
    expect(g.reason, 'low server TPS');
    g.decide(normal, limits(), const Duration(seconds: 6));
    expect(g.reason, 'recovering');
    g.decide(normal, limits(), const Duration(seconds: 16));
    expect(g.taskSlots, 2);
  });

  test('serious heat reduces concurrency, critical heat stops admission', () {
    final g = ProjectGovernor();
    for (final heat in [2, 3]) {
      g.decide(
        ProjectHostSample(8, 16384, 10000, false, 0, {}, thermal: heat),
        limits(),
        Duration.zero,
      );
      expect(g.reason, 'thermal pressure');
      expect(g.taskSlots, heat == 2 ? 1 : 0);
    }
  });

  test(
    'queue wakeups handle hold, cancellation and resume without relaunch',
    () async {
      var policy = limits(ProjectMode.hold);
      final admission = ProjectAdmission(
        () => policy,
        probe: (_) async => normal,
      );
      bool cancelled = false;
      Future<int> submit() => admission.run(
        run: 'r',
        key: 'demo',
        ceiling: limits(),
        memory: 2048,
        workers: 2,
        auto: true,
        cancelled: () => cancelled,
        build: (a) async {
          expect(a.testForks, 1);
          expect(a.workers, 1);
          return a.workers;
        },
      );
      final waiting = submit();
      await Future<void>.delayed(Duration.zero);
      expect(admission.snapshot['waiting'], {'new builds on hold': 1});
      cancelled = true;
      admission.wake();
      await expectLater(waiting, throwsStateError);
      cancelled = false;
      final resumed = submit();
      await Future<void>.delayed(Duration.zero);
      policy = limits(ProjectMode.quiet);
      admission.wake();
      expect(await resumed, 1);
    },
  );

  test(
    'running grants survive a reduction while the task allowance changes',
    () async {
      var policy = limits();
      final admission = ProjectAdmission(
        () => policy,
        probe: (_) async => normal,
      );
      final done = Completer<void>();
      final job = admission.run(
        run: 'r',
        key: 'demo',
        ceiling: policy,
        memory: 2048,
        workers: 2,
        auto: true,
        build: (a) => done.future,
      );
      await Future<void>.delayed(Duration.zero);
      policy = limits(ProjectMode.quiet);
      admission.wake();
      await Future<void>.delayed(Duration.zero);
      expect(admission.snapshot['workersUsed'], 2);
      expect(admission.snapshot['taskSlots'], 1);
      done.complete();
      await job;
    },
  );
}
