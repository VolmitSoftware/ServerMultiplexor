/// Offline Gradle integration check. Pass the path to an installed Gradle
/// executable. Requires a compatible JAVA_HOME and cached JUnit 4.13.2.
library;

import 'dart:async';
import 'dart:io';

import 'package:multiplexor/services/projects/project_allocation.dart';
import 'package:multiplexor/services/projects/project_files.dart';
import 'package:multiplexor/services/projects/project_gradle_plugin.dart';
import 'package:multiplexor/services/projects/project_process.dart';
import 'package:path/path.dart' as p;

const String _build = 'check/build';

Future<void> main(List<String> args) async {
  final Directory dir = Directory.systemTemp.createTempSync(
    'mux-gradle-check-',
  );
  File file(String name) => File(p.join(dir.path, name));
  void write(String name, String content) => file(name)
    ..createSync(recursive: true)
    ..writeAsStringSync(content);
  try {
    _writeSample(write);
    final File heartbeat = file('worker.json');
    // Two forks and 1024 MiB per fork, whatever the sample asks for.
    final ProjectAllocation allocation = ProjectAllocation(2, 5120);
    final Directory tasks = Directory(p.join(dir.path, 'tasks'))..createSync();
    bool paused = false;
    void publish() => projectAtomicJson(heartbeat, <String, Object?>{
      'allocation': <String, Object?>{
        'sampledAt': DateTime.now().millisecondsSinceEpoch,
        'paused': <String>[if (paused) _build],
      },
    });
    final Timer pulse = Timer.periodic(
      const Duration(seconds: 2),
      (_) => publish(),
    );

    Future<ProjectProcessResult> gradle(
      List<String> arguments, {
      void Function(String)? onLine,
      File? governor,
    }) async {
      publish();
      final ProjectProcessResult result = await runProjectProcess(
        background: true,
        executable: args.single,
        directory: dir.path,
        arguments: <String>[
          '--offline',
          '--no-daemon',
          ...allocation.gradleArguments(
            projectJvm: projectJvmArguments(dir.path),
          ),
          '--console=plain',
          '--init-script',
          file('budget.init.gradle').path,
          '--init-script',
          file('progress.init.gradle').path,
          ...arguments,
        ],
        environment: <String, String>{
          ...allocation.environment,
          'EXPECTED_FORKS': '${allocation.testForks}',
          'EXPECTED_FORK_HEAP': '${allocation.forkHeapMiB}',
          'EXPECTED_PROCESSORS': '${Platform.numberOfProcessors}',
          'MULTIPLEXOR_GOVERNOR': (governor ?? heartbeat).path,
          'MULTIPLEXOR_BUILD': _build,
          'MULTIPLEXOR_TASKS': tasks.path,
        },
        timeout: const Duration(minutes: 3),
        log: file('build.log'),
        onLine: onLine,
      );
      if (result.exitCode != 0) {
        throw StateError(
          'Gradle failed with code ${result.exitCode}\n'
          '${result.lines.join('\n')}',
        );
      }
      return result;
    }

    void check(bool passed, String name, ProjectProcessResult result) {
      if (!passed) {
        throw StateError('Failed: $name\n${result.lines.join('\n')}');
      }
      stdout.writeln('ok  $name');
    }

    try {
      for (final bool replay in <bool>[false, true]) {
        final List<String> events = <String>[];
        final Stopwatch waited = Stopwatch();
        Timer? resume;
        paused = true;
        final ProjectProcessResult result = await gradle(
          <String>['--rerun-tasks', '--configuration-cache', 'test'],
          onLine: (String line) {
            if (line.startsWith('MULTIPLEXOR_PAUSED ')) {
              events.add('paused');
              waited.start();
              // Longer than the task timeout in the sample build.
              resume ??= Timer(const Duration(seconds: 18), () {
                paused = false;
                publish();
              });
            } else if (line.startsWith('MULTIPLEXOR_RESUMED ')) {
              waited.stop();
              events.add('resumed');
            } else if (line.endsWith('_COMPILED')) {
              events.add(line);
            }
          },
        );
        check(
          // The included build waits on its own.
          events.toSet().join(',') ==
              'paused,resumed,SUPPORT_COMPILED,MAIN_COMPILED,TEST_COMPILED',
          replay
              ? 'a cached configuration pauses as well'
              : 'a paused build waits at its next task and then continues',
          result,
        );
        check(
          waited.elapsed > const Duration(seconds: 15),
          'waiting does not count towards a task timeout',
          result,
        );
        check(
          file('build/test-results/test/TEST-DemoTest.xml').existsSync(),
          'heaps, forks and compilers follow Multiplexor',
          result,
        );
        check(
          tasks.listSync().isEmpty,
          'running tasks are listed and finished ones are not',
          result,
        );
        if (replay) {
          check(
            result.lines.any(
              (String line) => line.contains('Reusing configuration cache'),
            ),
            'the configuration cache is reused',
            result,
          );
        }
      }

      final Directory results = Directory(
        p.join(dir.path, 'build', 'test-results', 'test'),
      );
      results.deleteSync(recursive: true);
      final ProjectProcessResult skipped = await gradle(<String>[
        '--init-script',
        file('skip-tests.init.gradle').path,
        'test',
      ]);
      check(!results.existsSync(), 'tests can be skipped', skipped);

      // A heartbeat nobody updates any more must not hold a build.
      final File stale = file('stale.json');
      projectAtomicJson(stale, <String, Object?>{
        'allocation': <String, Object?>{
          'sampledAt': 0,
          'paused': <String>[_build],
        },
      });
      final ProjectProcessResult alone = await gradle(<String>[
        'test',
      ], governor: stale);
      check(
        results.existsSync() &&
            !alone.lines.any(
              (String line) => line.startsWith('MULTIPLEXOR_PAUSED'),
            ),
        'a build continues without its coordinator',
        alone,
      );
    } finally {
      pulse.cancel();
    }
  } finally {
    dir.deleteSync(recursive: true);
  }
}

/// A composite build that asks for resources in every way a project can.
void _writeSample(void Function(String, String) write) {
  write(
    'settings.gradle',
    "rootProject.name = 'governor-check'\nincludeBuild 'support'",
  );
  write('gradle.properties', '''
org.gradle.jvmargs=-Xmx300m -XX:MaxMetaspaceSize=64m -Dkept.setting=yes
org.gradle.workers.max=1
org.gradle.parallel=false
''');
  write('support/settings.gradle', "rootProject.name = 'support'");
  write('support/build.gradle', '''
plugins { id 'java' }
// The first task of the build is the one that waits, and for longer than this.
tasks.named('compileJava') {
    timeout = java.time.Duration.ofSeconds(15)
    doLast { logger.lifecycle('SUPPORT_COMPILED') }
}
''');
  write('support/src/main/java/Support.java', 'public class Support {}');
  write('build.gradle', r'''
plugins { id 'java' }
repositories { mavenCentral() }
dependencies { testImplementation 'junit:junit:4.13.2' }
int forks = Integer.parseInt(System.getenv('EXPECTED_FORKS'))
String heap = System.getenv('EXPECTED_FORK_HEAP') + 'm'
assert gradle.startParameter.maxWorkerCount == 2
assert gradle.startParameter.parallelProjectExecutionEnabled
assert Runtime.runtime.availableProcessors() == 2
assert Runtime.runtime.maxMemory() > 2000L * 1024L * 1024L
assert System.getProperty('kept.setting') == 'yes'
assert providers.gradleProperty('org.gradle.jvmargs').get().contains('-Dkept.setting=yes')
tasks.withType(JavaCompile).configureEach {
    options.forkOptions.memoryMaximumSize = '64m'
}
tasks.named('compileJava') {
    dependsOn gradle.includedBuild('support').task(':compileJava')
    doLast { logger.lifecycle('MAIN_COMPILED') }
}
tasks.named('compileTestJava') {
    options.fork = true
    options.forkOptions.jvmArgs = ['-Xmx70m', '-XX:ActiveProcessorCount=1', '-Dkept.compiler=yes']
    doFirst {
        assert options.forkOptions.memoryMaximumSize == heap
        assert options.forkOptions.jvmArgs == ['-Dkept.compiler=yes', '-XX:ActiveProcessorCount=4']
    }
    doLast { logger.lifecycle('TEST_COMPILED') }
}
tasks.named('test') {
    maxParallelForks = 1
    maxHeapSize = '64m'
    jvmArgs('-XX:ParallelGCThreads=7', '--enable-native-access=ALL-UNNAMED')
    doFirst {
        assert maxParallelForks == forks
        assert maxHeapSize == heap
        assert jvmArgs.contains('--enable-native-access=ALL-UNNAMED')
        assert !jvmArgs.contains('-XX:ParallelGCThreads=7')
        // Finished tasks are reported a moment after the next one starts.
        File running = new File(System.getenv('MULTIPLEXOR_TASKS'))
        for (int i = 0; i < 50 && running.list().length != 1; i++) Thread.sleep(100L)
        assert running.list().toList() == ['%3Atest']
    }
}
''');
  write(
    'src/main/java/Demo.java',
    'public class Demo { public static int value() { return 42; } }',
  );
  write('src/test/java/DemoTest.java', '''
public class DemoTest {
    @org.junit.Test public void check() {
        org.junit.Assert.assertEquals(42, Demo.value());
        // Test code sizes its executors from the real CPU count.
        org.junit.Assert.assertEquals(
            Integer.parseInt(System.getenv("EXPECTED_PROCESSORS")),
            Runtime.getRuntime().availableProcessors());
        org.junit.Assert.assertTrue(Runtime.getRuntime().maxMemory() > 500L * 1024L * 1024L);
        if (System.getProperty("os.name").startsWith("Mac")) {
            org.junit.Assert.assertTrue(Boolean.getBoolean("apple.awt.UIElement"));
        }
    }
}
''');
  write('budget.init.gradle', projectBudgetInit);
  write('progress.init.gradle', projectProgressInit);
  write('skip-tests.init.gradle', projectSkipTestsInit);
}
