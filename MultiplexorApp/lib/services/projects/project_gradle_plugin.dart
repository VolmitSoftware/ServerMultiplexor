import 'dart:io';

import 'package:path/path.dart' as p;

/// A script of its own, because nested builds receive the same init scripts
/// and run their tests again once this one is gone.
const String projectSkipTestsInit = r'''
import org.gradle.api.tasks.testing.Test

gradle.projectsEvaluated {
    gradle.rootProject.allprojects { project ->
        project.tasks.withType(Test).configureEach { Test test ->
            test.enabled = false
        }
    }
}
''';

/// Keeps one empty file per running task in `MULTIPLEXOR_TASKS`. Gradle names
/// a task only once it prints something, so a long test would go unseen.
/// Changes no output, so it is not part of a target's fingerprint.
const String projectProgressInit = r'''
import org.gradle.api.services.BuildService
import org.gradle.api.services.BuildServiceParameters
import org.gradle.build.event.BuildEventsListenerRegistry
import org.gradle.tooling.events.FinishEvent
import org.gradle.tooling.events.OperationCompletionListener

abstract class MultiplexorProgress implements BuildService<BuildServiceParameters.None>, OperationCompletionListener {
    static File marker(String task) {
        new File(System.getenv('MULTIPLEXOR_TASKS'), URLEncoder.encode(task, 'UTF-8'))
    }

    static void started(String task) {
        try {
            marker(task).createNewFile()
        } catch (IOException ignored) {
            // The list is only for display.
        }
    }

    @Override
    void onFinish(FinishEvent event) { marker(event.descriptor.taskPath).delete() }
}

abstract class MultiplexorProgressPlugin implements Plugin<Gradle> {
    @Override
    void apply(Gradle gradle) {
        def progress = gradle.sharedServices.registerIfAbsent('multiplexorProgress', MultiplexorProgress) {}
        gradle.services.get(BuildEventsListenerRegistry).onTaskCompletion(progress)
        gradle.projectsEvaluated {
            gradle.rootProject.allprojects { project ->
                project.tasks.configureEach { task ->
                    task.onlyIf { current ->
                        MultiplexorProgress.started(current.identityPath.toString())
                        true
                    }
                }
            }
        }
    }
}

if (System.getenv('MULTIPLEXOR_TASKS')) apply plugin: MultiplexorProgressPlugin
''';

/// The tasks listed in [directory] by [projectProgressInit], longest running
/// first.
List<String> projectRunningTasks(Directory directory) {
  final List<(DateTime, String)> tasks = <(DateTime, String)>[
    if (directory.existsSync())
      for (final FileSystemEntity file in directory.listSync())
        if (file.statSync() case final FileStat stat
            when stat.type != FileSystemEntityType.notFound)
          (stat.modified, Uri.decodeQueryComponent(p.basename(file.path))),
  ]..sort(((DateTime, String) a, (DateTime, String) b) => a.$1.compareTo(b.$1));
  return <String>[for (final (DateTime _, String task) in tasks) task];
}

/// Bundled in the executable and installed only for Multiplexor Gradle runs.
/// It replaces every memory and thread setting of the projects, and lets a
/// build wait at its next task while the machine is crowded.
const String projectBudgetInit = r"""
import groovy.json.JsonSlurper
import javax.inject.Inject
import org.gradle.api.services.BuildService
import org.gradle.api.services.BuildServiceParameters
import org.gradle.api.tasks.compile.JavaCompile
import org.gradle.api.tasks.testing.Test
import org.gradle.internal.work.WorkerLeaseService

abstract class MultiplexorForkBudget implements BuildService<BuildServiceParameters.None> {}

abstract class MultiplexorTurn implements BuildService<BuildServiceParameters.None> {
    private long checkedAt
    private boolean paused
    private int waiting

    // Keep the live heartbeat out of task inputs and artifact fingerprints.
    synchronized boolean mustWait() {
        long now = System.nanoTime()
        if (checkedAt != 0L && now - checkedAt < 1000000000L) return paused
        checkedAt = now
        paused = false
        String location = System.getenv('MULTIPLEXOR_GOVERNOR')
        if (!location) return false
        File state = new File(location)
        try {
            // Nobody would ever resume this build once the coordinator is gone.
            long oldest = System.currentTimeMillis() - 15000L
            if (state.lastModified() < oldest) return false
            def allocation = new JsonSlurper().parse(state).allocation
            if (allocation?.sampledAt == null || allocation.sampledAt < oldest) return false
            paused = allocation.paused?.contains(System.getenv('MULTIPLEXOR_BUILD')) ?: false
        } catch (IOException | groovy.json.JsonException unreadable) {
            return false
        }
        return paused
    }

    synchronized boolean first() { waiting++ == 0 }

    synchronized boolean last() { --waiting == 0 }

    void await(Task task) {
        if (!mustWait()) return
        if (first()) task.logger.lifecycle('MULTIPLEXOR_PAUSED ' + task.identityPath)
        try {
            // Release the worker lease while waiting. A compiler or test
            // elsewhere in this build may need it in order to finish.
            task.services.get(WorkerLeaseService).blocking({
                while (mustWait()) Thread.sleep(500L)
            } as Runnable)
        } finally {
            if (last()) task.logger.lifecycle('MULTIPLEXOR_RESUMED ' + task.identityPath)
        }
    }
}

abstract class MultiplexorGovernorPlugin implements Plugin<Gradle> {
    // Settings a project may give its JVMs that size them.
    private static final String RESOURCE = '-Xm[snx]\\S+|-XX:(?:ActiveProcessorCount|ParallelGCThreads|' +
        'ConcGCThreads|CICompilerCount|MaxHeapSize|InitialHeapSize|MaxRAM|MaxRAMPercentage|' +
        'InitialRAMPercentage|MinRAMPercentage)=\\S+'

    private static List<String> jvmArguments(Collection<String> project, List<String> own) {
        return (project ?: []).findAll { !(it.toString() ==~ MultiplexorGovernorPlugin.RESOURCE) } + own
    }

    @Override
    void apply(Gradle gradle) {
        def turn = gradle.sharedServices.registerIfAbsent('multiplexorTurn', MultiplexorTurn) {}
        def forkBudget = gradle.sharedServices.registerIfAbsent('multiplexorForkBudget', MultiplexorForkBudget) {
            maxParallelUsages.set(1)
        }
        int forks = Integer.parseInt(System.getenv('MULTIPLEXOR_TEST_FORKS') ?: '1')
        int heap = Integer.parseInt(System.getenv('MULTIPLEXOR_FORK_HEAP_MIB') ?: '512')
        boolean mac = System.getProperty('os.name').startsWith('Mac')
        gradle.projectsEvaluated {
            gradle.rootProject.allprojects { project ->
                project.tasks.configureEach { task ->
                    task.usesService(turn)
                    // A task timeout starts after this check, so waiting never counts towards it.
                    task.onlyIf { current ->
                        turn.get().await(current)
                        true
                    }
                }
                project.tasks.withType(Test).configureEach { test ->
                    test.usesService(forkBudget)
                    test.maxParallelForks = forks
                    test.maxHeapSize = "${heap}m"
                    test.minHeapSize = "${Math.min(heap, 256)}m"
                    // Test code sizes its own executors from the real CPU count;
                    // masking that count can deadlock barriers and futures.
                    test.jvmArgs = MultiplexorGovernorPlugin.jvmArguments(test.jvmArgs, ['-XX:ParallelGCThreads=2', '-XX:ConcGCThreads=1'])
                    // Keep Swing tests functional without activating the test JVM.
                    if (mac) test.systemProperty('apple.awt.UIElement', 'true')
                }
                project.tasks.withType(JavaCompile).configureEach { compile ->
                    // A toolchain can move the compiler into its own process without options.fork.
                    def options = compile.options.forkOptions
                    options.memoryMaximumSize = "${heap}m"
                    options.memoryInitialSize = "${Math.min(heap, 256)}m"
                    // Compiler arguments are task inputs, so they must not follow the grant.
                    if (compile.options.fork) {
                        options.jvmArgs = MultiplexorGovernorPlugin.jvmArguments(options.jvmArgs, ['-XX:ActiveProcessorCount=4'])
                    }
                }
            }
        }
    }
}

apply plugin: MultiplexorGovernorPlugin
""";
