import 'dart:io';

import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_governor.dart';
import 'package:multiplexor/services/projects/project_host.dart';
import 'package:test/test.dart';

ProjectBuildLimits limits([ProjectMode mode = ProjectMode.auto]) =>
    ProjectBuildLimits(
      jobs: 8,
      workers: 8,
      memoryMiB: 16384,
      mode: mode,
      auto: true,
    );

ProjectHostSample host({
  double builds = 0,
  double other = 0,
  bool pressure = false,
  int thermal = 0,
}) => ProjectHostSample(
  8,
  16384,
  10000,
  pressure,
  100 * (builds + other) / 8,
  const <int, int>{},
  buildCores: builds,
  thermal: thermal,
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

  test('work the coordinator does itself counts as build load', () async {
    final ProjectHostProbe probe = ProjectHostProbe();
    // Copying sources and running Git happen before a target has a process.
    final Process helper = await Process.start('/bin/sh', <String>[
      '-c',
      'while :; do :; done',
    ]);
    try {
      await probe.sample(<int>{});
      final Stopwatch elapsed = Stopwatch()..start();
      double? cores;
      while ((cores ?? 0) <= 0 && elapsed.elapsed.inSeconds < 20) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        cores = (await probe.sample(<int>{})).buildCores;
      }
      expect(cores, greaterThan(0));
    } finally {
      helper.kill(ProcessSignal.sigkill);
      await helper.exitCode;
    }
  }, skip: Platform.isWindows);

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

  ProjectGovernor governor(
    List<ProjectHostSample> samples, {
    ProjectMode mode = ProjectMode.auto,
    double? serverTps,
  }) {
    final ProjectGovernor governor = ProjectGovernor();
    Duration now = Duration.zero;
    for (final ProjectHostSample sample in samples) {
      governor.observe(sample, limits(mode), now, serverTps: serverTps);
      now += const Duration(seconds: 2);
    }
    return governor;
  }

  test('one core stays free and builds never count as competition', () {
    expect(governor(<ProjectHostSample>[host()]).cores, 7);
    expect(governor(<ProjectHostSample>[host(builds: 8)]).cores, 7);
  });

  test('other programs shrink the budget by what they use on average', () {
    final List<ProjectHostSample> steady = List<ProjectHostSample>.filled(
      6,
      host(builds: 3, other: 4),
    );
    expect(governor(steady).cores, 3);
    expect(governor(steady).otherCores, 4);
    // One busy sample in ten seconds is no reason to change course.
    expect(
      governor(<ProjectHostSample>[
        for (int index = 0; index < 5; index++) host(builds: 3),
        host(builds: 3, other: 5),
      ]).cores,
      6,
    );
    expect(
      governor(List<ProjectHostSample>.filled(6, host(other: 8))).cores,
      1,
    );
  });

  test('idle cores count once they were idle for ten seconds', () {
    final ProjectHostSample quiet = host(builds: 2);
    expect(governor(<ProjectHostSample>[quiet, quiet]).idleCores, isNull);
    expect(
      governor(List<ProjectHostSample>.filled(6, quiet)).idleCores,
      closeTo(6, 0.01),
    );
  });

  test('memory pressure, heat and slow servers stop new builds', () {
    for (final (ProjectHostSample sample, double? tps, String reason)
        in <(ProjectHostSample, double?, String)>[
          (host(pressure: true), null, 'memory pressure'),
          (host(thermal: 2), null, 'thermal pressure'),
          (host(), 18.9, 'low server TPS'),
        ]) {
      final ProjectGovernor strained = governor(<ProjectHostSample>[
        sample,
      ], serverTps: tps);
      expect(strained.reason, reason);
      expect(strained.strained, isTrue);
    }
    expect(
      governor(<ProjectHostSample>[host()], serverTps: 19.2).reason,
      isNull,
    );
  });

  test('slow servers need 19.5 TPS to recover', () {
    final ProjectGovernor governor = ProjectGovernor();
    void observe(int second, double? tps) => governor.observe(
      host(),
      limits(),
      Duration(seconds: second),
      serverTps: tps,
    );
    observe(0, 18.9);
    observe(2, 19.2);
    expect(governor.strained, isTrue);
    observe(4, 19.6);
    expect(governor.strained, isFalse);
    observe(6, 12);
    observe(8, null);
    expect(governor.strained, isFalse, reason: 'the reading expired');
  });

  test('servers that stay slow without builds stop holding them back', () {
    final ProjectGovernor governor = ProjectGovernor();
    void observe(int second, double tps) => governor.observe(
      host(),
      limits(),
      Duration(seconds: second),
      serverTps: tps,
    );
    for (int second = 0; second <= 60; second += 2) {
      observe(second, 12);
    }
    expect(governor.strained, isFalse);
    observe(62, 20);
    observe(64, 12);
    expect(governor.strained, isTrue);
  });

  test('hold and quiet are not a strain on the machine', () {
    final ProjectGovernor hold = governor(<ProjectHostSample>[
      host(),
    ], mode: ProjectMode.hold);
    expect(hold.reason, 'new builds on hold');
    expect(hold.strained, isFalse);
    final ProjectGovernor quiet = governor(<ProjectHostSample>[
      host(),
    ], mode: ProjectMode.quiet);
    expect(quiet.reason, 'quiet');
    expect(quiet.cores, 1);
    expect(quiet.strained, isFalse);
  });
}
