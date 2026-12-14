/// Offline Gradle integration check. Pass the path to an installed Gradle
/// executable. Requires a compatible JAVA_HOME and cached JUnit 4.13.2.
library;

import 'dart:async';
import 'dart:io';

import 'package:multiplexor/services/projects/project_admission.dart';
import 'package:multiplexor/services/projects/project_build_limits.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_governor.dart';
import 'package:multiplexor/services/projects/project_host.dart';
import 'package:multiplexor/services/projects/project_gradle_plugin.dart';
import 'package:multiplexor/services/projects/project_process.dart';
import 'package:path/path.dart' as p;

Future<void> main(List<String> args) async {
  final dir = Directory.systemTemp.createTempSync('mux-gradle-check-');
  File file(String name) => File(p.join(dir.path, name));
  void write(String name, String content) => file(name)
    ..createSync(recursive: true)
    ..writeAsStringSync(content);
  try {
    write(
      'settings.gradle',
      "rootProject.name = 'governor-check'\nincludeBuild 'support'",
    );
    write('support/settings.gradle', "rootProject.name = 'support'");
    write('support/build.gradle', "plugins { id 'java' }");
    write('support/src/main/java/Support.java', 'public class Support {}');
    write('build.gradle', r'''
plugins { id 'java' }
repositories { mavenCentral() }
dependencies { testImplementation 'junit:junit:4.13.2' }
tasks.named('compileJava') {
    dependsOn gradle.includedBuild('support').task(':compileJava')
    doLast { logger.lifecycle('MAIN_COMPILED') }
}
tasks.named('compileTestJava') {
    options.fork = true
    doLast { logger.lifecycle('TEST_COMPILED') }
}
tasks.named('test') {
    // The 1536 MiB fork pool can fit two 768 MiB test JVMs.
    maxHeapSize = '768M'
    doFirst {
        assert maxParallelForks == 2
        assert maxHeapSize == '768m'
    }
}
''');
    write(
      'src/main/java/Demo.java',
      'public class Demo { public static int value() { return 42; } }',
    );
    write('src/test/java/DemoTest.java', '''
public class DemoTest {
    @org.junit.Test public void asyncProgress() throws Exception {
        int detected = Runtime.getRuntime().availableProcessors();
        org.junit.Assert.assertEquals(Integer.parseInt(System.getenv("MUX_PROBE_PROCESSORS")), detected);
        org.junit.Assume.assumeTrue(detected >= 3);
        java.util.concurrent.CountDownLatch started = new java.util.concurrent.CountDownLatch(1);
        java.util.concurrent.CountDownLatch release = new java.util.concurrent.CountDownLatch(1);
        java.util.concurrent.CompletableFuture<Void> first = java.util.concurrent.CompletableFuture.runAsync(() -> {
            started.countDown();
            try { release.await(); }
            catch (InterruptedException e) { throw new AssertionError(e); }
        });
        try {
            org.junit.Assert.assertTrue(started.await(5, java.util.concurrent.TimeUnit.SECONDS));
            java.util.concurrent.CompletableFuture.runAsync(() -> {}).get(5, java.util.concurrent.TimeUnit.SECONDS);
        } finally {
            release.countDown();
            first.get(5, java.util.concurrent.TimeUnit.SECONDS);
        }
    }
    @org.junit.Test public void check() {
        org.junit.Assert.assertEquals(42, Demo.value());
        if (System.getProperty("os.name").startsWith("Mac")) {
            org.junit.Assert.assertTrue(Boolean.getBoolean("apple.awt.UIElement"));
        }
    }
}
''');
    write('budget.init.gradle', projectBudgetInit);
    final state = file('worker.json');
    // Simulate a four-core host, then throttle an already active build.
    final policy = ProjectBuildLimits(
      jobs: 4,
      memoryMiB: 16384,
      workers: 4,
      auto: true,
      mode: ProjectMode.quiet,
    );
    final allocation = ProjectAllocation(4, 6144);
    final governor = ProjectGovernor();

    void publish(int slots) {
      final sample = ProjectHostSample(4, 16384, 12288, slots == 0, 0, {});
      // Startup under cache contention may exceed the 30 second pressure
      // drain interval. Advance simulated time only at the release signal.
      governor.decide(sample, policy, Duration(seconds: slots));
      projectAtomicJson(state, {'allocation': governor.snapshot});
    }

    int slots = 0;
    publish(slots);
    final pulse = Timer.periodic(
      const Duration(seconds: 2),
      (_) => publish(slots),
    );
    final events = <String>[];
    final timers = <Timer>[];
    final otherTask = file('gradle-slots.lock').openSync(mode: FileMode.append);
    bool holdingSlot = false;
    try {
      for (int iteration = 0; iteration < 2; iteration++) {
        events.clear();
        if (iteration == 1) {
          // A different process owns the only slot on cache replay. This
          // checks real file contention independently of a pressure pause.
          otherTask.lockSync(FileLock.exclusive, 0, 1);
          holdingSlot = true;
          slots = 1;
        } else {
          slots = 0;
        }
        publish(slots);
        final result = await runProjectProcess(
          background: true,
          executable: args.single,
          directory: dir.path,
          arguments: [
            '--offline',
            '--no-daemon',
            '--rerun-tasks',
            ...allocation.gradleArguments(dir.path, const []),
            '--configuration-cache',
            '--console=plain',
            '--stacktrace',
            '--init-script',
            file('budget.init.gradle').path,
            'test',
          ],
          environment: {
            ...allocation.environment,
            'MUX_PROBE_PROCESSORS': '${Platform.numberOfProcessors}',
            'MULTIPLEXOR_GOVERNOR': state.path,
          },
          timeout: const Duration(seconds: 90),
          log: file('build.log'),
          onLine: (line) {
            if (line.startsWith('MULTIPLEXOR_WAIT ')) {
              events.add(line);
              timers.add(
                Timer(const Duration(milliseconds: 650), () {
                  if (holdingSlot) {
                    otherTask.unlockSync(0, 1);
                    holdingSlot = false;
                  }
                  publish(slots = 1);
                }),
              );
            } else if (line.startsWith('MULTIPLEXOR_RESUME ')) {
              events.add(line);
              // Keep one slot for the whole composite build. Every task
              // after the first must be able to reuse it immediately.
            }
          },
        );
        if (result.exitCode != 0 ||
            result.lines.any((line) => line.contains('Using launch limits'))) {
          stderr.writeln(
            file('build.log').readAsLinesSync().take(65).join('\n'),
          );
          throw StateError('Gradle failed with code ${result.exitCode}');
        }
        final expected = [
          'MULTIPLEXOR_WAIT :support:compileJava',
          'MULTIPLEXOR_RESUME :support:compileJava',
        ];
        if (!result.lines.contains('TEST_COMPILED') ||
            !result.lines.contains('MAIN_COMPILED') ||
            events.join(',') != expected.join(',') ||
            !file('build/test-results/test/TEST-DemoTest.xml').existsSync()) {
          throw StateError('Expected $expected, got $events');
        }
        stdout.writeln(events.join('\n'));
        stdout.writeln('Java, forked Java and JUnit completed.');
        if (iteration == 1 &&
            !result.lines.any(
              (line) => line.contains('Reusing configuration cache'),
            )) {
          throw StateError(
            'Gradle did not reuse configuration: ${result.lines}',
          );
        }
      }
      stdout.writeln('Configuration cache replay passed.');
    } finally {
      otherTask.closeSync();
      pulse.cancel();
      for (final timer in timers) {
        timer.cancel();
      }
    }
  } finally {
    dir.deleteSync(recursive: true);
  }
}
