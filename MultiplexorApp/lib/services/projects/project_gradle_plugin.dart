/// Bundled in the executable and installed only for Multiplexor Gradle runs.
/// Keep the live heartbeat out of task inputs and artifact fingerprints.
const projectBudgetInit = r'''
import groovy.json.JsonSlurper
import java.nio.channels.FileLock
import java.nio.channels.OverlappingFileLockException
import javax.inject.Inject
import org.gradle.api.services.BuildService
import org.gradle.api.services.BuildServiceParameters
import org.gradle.api.tasks.testing.Test
import org.gradle.api.tasks.compile.JavaCompile
import org.gradle.build.event.BuildEventsListenerRegistry
import org.gradle.tooling.events.FinishEvent
import org.gradle.tooling.events.OperationCompletionListener
import org.gradle.tooling.events.task.TaskFinishEvent

abstract class MultiplexorForkBudget implements BuildService<BuildServiceParameters.None> {}

// One channel per invocation. Each byte is a shared permit across invocations.
// The OS releases all permits when a Gradle process dies, even on cancellation.
abstract class MultiplexorTasks implements BuildService<BuildServiceParameters.None>,
        OperationCompletionListener, AutoCloseable {
    private final Map<String, FileLock> held = [:]
    private RandomAccessFile permits

    private synchronized boolean claim(File state, String path, int slots) {
        if (slots <= 0) return false
        if (permits == null) {
            permits = new RandomAccessFile(new File(state.parentFile, 'gradle-slots.lock'), 'rw')
        }
        // Wait for old grants above a reduced limit to drain. Keep each
        // live grant one byte wide so an increase can take effect immediately.
        try {
            FileLock higher = permits.channel.tryLock(slots, Long.MAX_VALUE - slots, false)
            if (higher == null) return false
            higher.release()
        } catch (OverlappingFileLockException draining) {
            return false
        }
        for (int index = 0; index < slots; index++) {
            try {
                FileLock lock = permits.channel.tryLock(index, 1L, false)
                if (lock != null) {
                    held.put(path, lock)
                    return true
                }
            } catch (OverlappingFileLockException busy) {
                // Another task in this Gradle JVM owns this slot.
            }
        }
        return false
    }

    void enter(Task task) {
        String location = System.getenv('MULTIPLEXOR_GOVERNOR')
        if (!location) return
        File state = new File(location)
        // Composite builds can each have a :compileJava. Completion events
        // carry the build-qualified identity, not the local task path.
        String path = task.identityPath.toString()
        long started = System.nanoTime()
        boolean waiting = false
        try {
            while (true) {
                if (!state.isFile() || System.currentTimeMillis() - state.lastModified() > 15000L) {
                    task.logger.warn("Multiplexor heartbeat expired. Using launch limits for " + path)
                    return
                }
                def allocation = new JsonSlurper().parse(state).allocation
                if (!(allocation?.taskSlots instanceof Number)) return
                if (allocation.sampledAt != null && System.currentTimeMillis() - allocation.sampledAt > 15000L) {
                    task.logger.warn("Multiplexor sample expired. Using launch limits for " + path)
                    return
                }
                int slots = allocation.taskSlots.intValue()
                if (claim(state, path, slots)) return
                // A Gradle task timeout includes doFirst. A lost event or a
                // parent waiting on nested Gradle must never wedge the queue.
                if (System.nanoTime() - started >= 15000000000L) {
                    task.logger.warn("Multiplexor permit wait expired. Using launch limits for " + path)
                    return
                }
                if (!waiting) {
                    task.logger.lifecycle("MULTIPLEXOR_WAIT " + path)
                    waiting = true
                }
                // Release the worker lease while waiting. A compiler or test
                // elsewhere in this build may need it in order to finish.
                task.services.get(org.gradle.internal.work.WorkerLeaseService).blocking({
                    Thread.sleep(200L)
                } as Runnable)
            }
        } catch (IOException | groovy.json.JsonException unavailable) {
            task.logger.warn("Multiplexor coordinator unavailable. Using launch limits for " + path)
        } finally {
            if (waiting) task.logger.lifecycle("MULTIPLEXOR_RESUME " + path)
        }
    }

    synchronized void release(String path) {
        held.remove(path)?.release()
    }

    @Override
    void onFinish(FinishEvent event) {
        // Also release on failure, when Gradle skips doLast.
        if (event instanceof TaskFinishEvent) release(event.descriptor.taskPath)
    }

    @Override
    synchronized void close() {
        permits?.close()
        held.clear()
    }
}

abstract class MultiplexorGovernorPlugin implements Plugin<Gradle> {
    @Inject abstract BuildEventsListenerRegistry getEvents()

    // Gradle accepts JVM heap sizes in bytes, KiB, MiB or GiB.
    private static long heapMiB(String value) {
        if (!value) return 0L
        def size = value.trim() =~ /(?i)^([0-9]+)([kmg]?)$/
        if (!size.matches()) return 0L
        long amount = Long.parseLong(size.group(1))
        switch (size.group(2).toLowerCase(Locale.ROOT)) {
            case 'g': return amount * 1024L
            case 'm': return amount
            case 'k': return (amount + 1023L).intdiv(1024L)
            default: return (amount + 1048575L).intdiv(1048576L)
        }
    }

    @Override
    void apply(Gradle gradle) {
        def gate = gradle.sharedServices.registerIfAbsent('multiplexorTasks', MultiplexorTasks) {}
        events.onTaskCompletion(gate)
        def forkBudget = gradle.sharedServices.registerIfAbsent('multiplexorForkBudget', MultiplexorForkBudget) {
            maxParallelUsages.set(1)
        }
        int workers = Integer.parseInt(System.getenv('MULTIPLEXOR_GRADLE_WORKERS') ?: '1')
        int forks = Integer.parseInt(System.getenv('MULTIPLEXOR_TEST_FORKS') ?: '1')
        int heap = Integer.parseInt(System.getenv('MULTIPLEXOR_FORK_HEAP_MIB') ?: '512')
        boolean mac = System.getProperty('os.name').startsWith('Mac')
        gradle.beforeProject { project ->
            project.tasks.withType(Test).configureEach {
                maxParallelForks = forks
                // Keep Swing tests functional without activating the test JVM.
                if (mac) systemProperty('apple.awt.UIElement', 'true')
            }
        }
        gradle.projectsEvaluated {
            gradle.rootProject.allprojects { project ->
                project.tasks.configureEach { task ->
                    boolean java = task instanceof JavaCompile
                    boolean test = task instanceof Test
                    boolean kotlin = task.class.name.startsWith('org.jetbrains.kotlin.gradle.tasks.KotlinCompile')
                    if (!java && !test && !kotlin) return
                    task.usesService(gate)
                    task.doFirst('Multiplexor build allowance') { current -> gate.get().enter(current) }
                    // Release synchronously. Included builds may buffer
                    // completion events until the parent build drains.
                    task.doLast('Release Multiplexor allowance') { current ->
                        gate.get().release(current.identityPath.toString())
                    }
                    if (test) {
                        task.usesService(forkBudget)
                        // Honour the test's heap within the shared pool.
                        // More available CPUs must not shrink individual
                        // test JVMs below a project's working set.
                        int pool = heap * forks
                        long requested = MultiplexorGovernorPlugin.heapMiB(task.maxHeapSize)
                        int forkHeap = (int) Math.min((long) pool, Math.max((long) heap, requested))
                        task.maxParallelForks = Math.min(task.maxParallelForks, pool.intdiv(forkHeap))
                        task.maxHeapSize = "${forkHeap}m"
                        task.minHeapSize = "${Math.min(forkHeap, 256)}m"
                        // The worker grant controls Gradle concurrency. Test
                        // code sizes its own executors from the real CPU count;
                        // masking that count can deadlock barriers and futures.
                    } else if (java && task.options.fork) {
                        task.usesService(forkBudget)
                        def options = task.options.forkOptions
                        options.memoryMaximumSize = "${heap * forks}m"
                        options.memoryInitialSize = "${Math.min(heap * forks, 256)}m"
                        options.jvmArgs += ["-XX:ActiveProcessorCount=${workers}".toString()]
                    }
                }
            }
        }
    }
}

apply plugin: MultiplexorGovernorPlugin
''';
