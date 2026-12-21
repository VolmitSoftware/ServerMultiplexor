import 'dart:async';

import 'package:multiplexor/services/projects/project_admission.dart';
import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_host.dart';
import 'package:test/test.dart';

void main() {
  final limits = ProjectBuildLimits(
    auto: true,
    jobs: 8,
    memoryMiB: 8192,
    workers: 8,
  );
  test('workers, forks and heap grow beyond legacy target hints', () async {
    final host = ProjectBuildLimits(
      auto: true,
      jobs: 18,
      workers: 18,
      memoryMiB: 131072,
    );
    final admission = ProjectAdmission(
      () => host,
      probe: (_) async =>
          const ProjectHostSample(18, 131072, 73728, false, 10, {}),
    );
    final allocation = await admission.run(
      run: 'one',
      key: 'compile',
      ceiling: host,
      memory: 2048,
      workers: 2,
      auto: true,
      build: (a) async => a,
    );
    expect(allocation.workers, 18);
    expect(allocation.memoryMiB, greaterThan(2048));
    expect(allocation.daemonHeapMiB, greaterThan(2048));
    expect(allocation.testForks, greaterThan(1));
    final args = allocation.gradleArguments('.', const [
      '-Dorg.gradle.jvmargs=-Xmx2g -XX:ActiveProcessorCount=2 -Dfile.encoding=UTF-8',
    ]);
    expect(args, contains('--max-workers=18'));
    final jvm = args.singleWhere(
      (arg) => arg.startsWith('-Dorg.gradle.jvmargs='),
    );
    expect(jvm, contains('-XX:ActiveProcessorCount=18'));
    expect(jvm, isNot(contains('-Xmx2g')));
    expect(jvm, contains('-Dfile.encoding=UTF-8'));
    expect(args, isNot(contains('--no-parallel')));
  });

  test('automatic memory grants stay within live headroom', () async {
    final admission = ProjectAdmission(
      () => limits,
      probe: (_) async =>
          const ProjectHostSample(8, 16384, 6144, false, 10, {}),
    );
    final a = await admission.run(
      run: 'one',
      key: 'compile',
      ceiling: limits,
      memory: 2048,
      workers: 2,
      auto: true,
      build: (a) async => a,
    );
    expect(a.memoryMiB, 4096);
  });

  test(
    'single-worker compilers can use spare memory in a wide queue',
    () async {
      final policy = ProjectBuildLimits(
        auto: true,
        jobs: 2,
        workers: 2,
        memoryMiB: 16384,
      );
      final admission = ProjectAdmission(
        () => policy,
        probe: (_) async =>
            const ProjectHostSample(2, 16384, 10240, false, 0, {}),
      );
      final grants = await Future.wait([
        for (final key in ['a', 'b'])
          admission.run(
            run: 'run',
            key: key,
            ceiling: policy,
            memory: 2048,
            workers: 2,
            auto: true,
            build: (a) async => a,
          ),
      ]);
      for (final a in grants) {
        expect(a.workers, 1);
        expect(a.daemonHeapMiB, 2048);
      }
    },
  );

  test('managed Gradle builds share workers within and across JVMs', () async {
    for (final cores in [4, 16, 36]) {
      final host = ProjectBuildLimits(
        auto: true,
        jobs: cores,
        memoryMiB: 262144,
        workers: cores,
      );
      final admission = ProjectAdmission(
        () => host,
        probe: (_) async =>
            ProjectHostSample(cores, 262144, 220000, false, 0, {}),
      );
      final stop = Completer<void>();
      final started = <int>[];
      final jobs = [
        for (var i = 0; i < cores; i++)
          admission.run<void>(
            run: 'r',
            key: 't$i',
            ceiling: host,
            memory: 2048,
            workers: 1,
            auto: true,
            elastic: true,
            build: (a) async {
              started.add(a.workers);
              await stop.future;
            },
          ),
      ];
      await Future<void>.delayed(Duration.zero);
      expect(started.length * started.length, cores);
      expect(started.reduce((a, b) => a + b), cores);
      stop.complete();
      await Future.wait(jobs);
    }
  });

  test('worker shares grow as the queue narrows', () async {
    final admission = ProjectAdmission(
      () => limits,
      probe: (_) async =>
          const ProjectHostSample(8, 16384, 14000, false, 50, {}),
    );
    final stop = Completer<void>();
    final started = <int>[];
    Future<void> build(String run) => admission.run(
      run: run,
      key: run,
      ceiling: limits,
      memory: 512,
      workers: 1,
      auto: true,
      build: (allocation) async {
        started.add(allocation.workers);
        await stop.future;
      },
    );
    final jobs = [
      build('first'),
      build('second'),
      build('third'),
      build('fourth'),
    ];
    await Future<void>.delayed(Duration.zero);
    expect(started, [2, 2, 2, 2]);
    stop.complete();
    await Future.wait(jobs);
    await build('last');
    expect(started.last, 8);
  });

  test(
    'pressure pauses admissions and clears while the queue is idle',
    () async {
      bool pressure = true;
      final admission = ProjectAdmission(
        () => limits,
        probe: (_) async => ProjectHostSample(8, 16384, 14000, pressure, 0, {}),
      );
      bool launched = false;
      final build = admission.run(
        run: 'one',
        key: 'task',
        ceiling: limits,
        workers: 1,
        memory: 1024,
        auto: true,
        build: (a) async {
          launched = true;
        },
      );
      await Future<void>.delayed(Duration.zero);
      expect(launched, isFalse);
      expect(admission.snapshot['waiting'], {'memory pressure': 1});
      pressure = false;
      await build.timeout(const Duration(seconds: 5));
      expect(launched, isTrue);
    },
  );

  test(
    'the host free-memory sample already excludes resident build memory',
    () async {
      final small = ProjectBuildLimits(jobs: 2, memoryMiB: 4096, workers: 2);
      final admission = ProjectAdmission(
        () => small,
        probe: (roots) async => ProjectHostSample(
          2,
          4096,
          roots.isEmpty ? 3072 : 1800,
          false,
          50,
          {if (roots.contains(20)) 20: 1024},
        ),
      );
      final stop = Completer<void>();
      final first = admission.run(
        run: 'one',
        key: 'a',
        ceiling: small,
        workers: 1,
        memory: 1200,
        auto: false,
        build: (a) async {
          a.pid = 20;
          await stop.future;
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      // 1800 MiB free - 512 MiB host reserve - 176 MiB future growth = 1112.
      await admission
          .run(
            run: 'two',
            key: 'b',
            ceiling: small,
            workers: 1,
            memory: 1000,
            auto: false,
            build: (a) async {},
          )
          .timeout(const Duration(seconds: 2));
      stop.complete();
      await first;
    },
  );

  test(
    'cancelled waiters and a target larger than idle capacity settle',
    () async {
      final admission = ProjectAdmission(
        () => limits,
        probe: (_) async => const ProjectHostSample(8, 4096, 1000, true, 0, {}),
      );
      bool cancel = false;
      final waiting = admission.run(
        run: 'one',
        key: 'a',
        ceiling: limits,
        workers: 1,
        memory: 512,
        auto: true,
        cancelled: () => cancel,
        build: (a) async {},
      );
      await Future<void>.delayed(Duration.zero);
      cancel = true;
      admission.wake();
      await expectLater(waiting, throwsStateError);
      await expectLater(
        admission.run(
          run: 'two',
          key: 'b',
          ceiling: limits,
          workers: 1,
          memory: 4096,
          auto: true,
          build: (a) async {},
        ),
        throwsStateError,
      );
    },
  );

  test(
    'a later automatic run borrows idle cores before the first finishes',
    () async {
      final admission = ProjectAdmission(
        () => limits,
        probe: (_) async => const ProjectHostSample(
          4,
          16384,
          14000,
          false,
          0,
          {},
          buildCores: 0,
        ),
      );
      final started = Completer<void>();
      final release = Completer<void>();
      Future<void> submit(String id) => admission.run<void>(
        run: id,
        key: 'alpha/$id',
        ceiling: limits,
        auto: true,
        elastic: true,
        workers: 1,
        memory: 512,
        build: (allocation) async {
          if (id == 'plugin') {
            started.complete();
            await release.future;
          } else {
            expect(admission.snapshot['running'], 2);
            expect(allocation.workers, greaterThan(0));
          }
        },
      );
      final first = submit('plugin');
      try {
        await started.future;
        expect(
          admission.snapshot['workersUsed'],
          admission.snapshot['workers'],
        );
        await submit('api').timeout(const Duration(seconds: 15));
      } finally {
        release.complete();
        await first;
      }
    },
  );

  test('a busy host lends unused workers within one automatic run', () async {
    final host = ProjectBuildLimits(
      auto: true,
      jobs: 16,
      workers: 16,
      memoryMiB: 65536,
    );
    final admission = ProjectAdmission(
      () => host,
      probe: (_) async => const ProjectHostSample(
        16,
        65536,
        60000,
        false,
        75,
        {},
        buildCores: 1,
      ),
    );
    final started = Completer<void>();
    final release = Completer<void>();
    Future<int> submit(String key) => admission.run<int>(
      run: 'batch',
      key: key,
      ceiling: host,
      auto: true,
      elastic: true,
      workers: 1,
      memory: 512,
      build: (grant) async {
        if (key == 'first') {
          started.complete();
          await release.future;
        }
        return grant.workers;
      },
    );
    final first = submit('first');
    try {
      await started.future;
      expect(admission.snapshot['workersUsed'], 16);
      final workers = await submit('next').timeout(const Duration(seconds: 15));
      // Four cores idle, one reserved for interactive work.
      expect(workers, 3);
      expect(admission.snapshot['taskSlots'], 4);
    } finally {
      release.complete();
      await first;
    }
  });

  test('a saved worker ceiling stays hard while the host is idle', () async {
    final ceiling = ProjectBuildLimits(workers: 1, jobs: 8, memoryMiB: 4096);
    final admission = ProjectAdmission(
      () => ceiling,
      probe: (_) async => const ProjectHostSample(8, 8192, 8000, false, 0, {}),
    );
    final stop = Completer<void>();
    final first = admission.run(
      run: 'one',
      key: 'a',
      ceiling: ceiling,
      workers: 1,
      memory: 512,
      auto: false,
      build: (a) => stop.future,
    );
    final started = Completer<void>();
    final other = admission.run(
      run: 'two',
      key: 'b',
      ceiling: ceiling,
      workers: 1,
      memory: 512,
      auto: false,
      build: (a) async {
        started.complete();
      },
    );
    await Future<void>.delayed(Duration.zero);
    expect(started.isCompleted, isFalse);
    expect(admission.snapshot['waiting'], {'explicit ceiling': 1});
    stop.complete();
    await Future.wait([first, other]);
  });
}
