# Live build scheduling in Multiplexor

Multiplexor ships its own Gradle plugin in the executable. Each managed target receives a generated init script. Projects need no additional repositories, dependencies or build file edits. Running Gradle directly outside Multiplexor leaves the plugin inactive.

## Operator controls

Press `p` on the main screen for Projects, then `p` for Limits. The same settings are available from the workspace CLI. They persist across dashboard exits and worker restarts.

| Action | Limits key | CLI |
|---|---|---|
| Clear manual limits and use available resources | `a` | `./multiplexor projects limits --auto` |
| Limit new work to one worker and one expensive task at a time | `w` | `./multiplexor projects limits --mode quiet` |
| Hold new builds and let active targets finish | `h` | `./multiplexor projects limits --mode hold` |
| Resume automatic scheduling | `r` | `./multiplexor projects limits --mode auto` |
| Inspect the live decision | | `./multiplexor projects limits --json` |

Press `z` on the main screen to resume a held queue. Hold applies to new target launches, including Gradle metadata reads. Cancellation still works. A scan that needs Gradle while held reports that it requires a resume.

Automatic scheduling is the default. To clear old limits on concurrent builds, total memory and workers, run the following command from the Multiplexor workspace.

```sh
./multiplexor projects limits --auto
```

Automatic mode stores no numeric build limits. The jobs, memory and worker counts printed by `projects limits` reflect detected hardware. The governor adjusts actual grants to available resources. The disk-cache setting is independent.

The scheduler uses target declarations and measured memory peaks as starting requirements. When memory is available, the daemon can receive the full declared working set even with one worker. A Java heap failure raises the next memory estimate based on the failed grant. JVM heap and fork settings are computed at launch. When many targets are ready, the scheduler divides the available workers between JVMs and parallel work inside each JVM. With 16 available workers it initially assigns four workers to each of four independent Gradle builds. A single ready target can use all 16. This avoids launching a separate JVM per core into the same Gradle cache.

An individual task must fit in available memory. Manual numeric limits remain available as a separate opt-in policy.

## Reading the dashboard

The main screen keeps the project, queue summary and reason beside the server and console view. Projects shows waiting tasks, available task slots, running targets and granted workers. The worker heartbeat exposes the same information to the CLI.

- `workersUsed` counts workers granted at launch. The running JVM keeps its original worker and heap settings.
- `nextWorkers` is the total budget for launch decisions. Already granted workers count against it.
- `taskSlots` controls how many participating compile and test tasks may run across invocations. Existing tasks finish if this drops.
- `reason`, `waiting` and `waitingTasks` explain the decision and identify blocked work. The target log records `MULTIPLEXOR_WAIT` and `MULTIPLEXOR_RESUME` events.

## Decision loop

The project coordinator samples the host about every two seconds while the queue is active. Queue changes also wake it. Only fresh host samples advance the CPU counter. Recovery uses a monotonic clock.

| Signal | Decision |
|---|---|
| Memory pressure reported by the OS or critical macOS thermal state | Stop new launches. Defer participating tasks for up to 30 seconds, then allow one at a time so an active build can finish and release memory. |
| Insufficient available memory for a target | Wait for memory, retaining a desktop reserve of one eighth of physical RAM up to 2 GiB. |
| Quiet mode, serious macOS thermal state or sustained low local TPS | Limit the next worker budget and task concurrency to one. |
| Competing CPU demand over two samples | Estimate other demand from host CPU minus owned build-tree CPU. Leave one core for interactive work, with at least one worker available when no hold applies. |
| More capacity available | Restore half the remaining headroom after each healthy two-second interval. |

The local dashboard publishes the highest of three distinct recent TPS readings for each running server, taking the lowest result across servers. Below 19 TPS activates protection. Recovery starts at 19.5 TPS or when the signal expires. Samples expire after ten seconds. The worker opens no additional server connections. CPU and memory scheduling continue with the dashboard closed.

On Unix, managed target commands launch with a niceness increment of five. This lets foreground work compete for CPU during a long compile. The scheduler cannot interrupt that compile, reduce the heap of an active JVM or change the number of forks of a running test task.

## Gradle integration

The [bundled plugin](../MultiplexorApp/lib/services/projects/project_gradle_plugin.dart) checks the worker heartbeat before Java compilation, KotlinCompile tasks and Gradle Test tasks that execute. The live budget stays out of the build fingerprint. The plugin code itself is fingerprinted. A plugin change can therefore cause a one-time cache miss.

A Gradle build service uses byte-range locks on a local file shared by managed builds. Tasks release permits synchronously on success. A completion listener handles failure using the full Gradle build and task path. After 15 seconds of waiting, a task logs a warning and falls back to its launch allocation to prevent deadlock. Process exit releases OS locks. During a wait the plugin uses Gradle's internal worker lease service to yield the worker. Future Gradle releases may require an update to that integration. Missing, unreadable or stale coordinator state falls back to the launch limits after a warning. A separate shared service keeps forked Java compilers and tests within their common memory reservation.

On macOS, the Gradle daemon and test JVMs use `apple.awt.UIElement=true` so Java can initialize Swing in the background. Tests still have access to the display. Multiplexor reduces parallel test forks to accommodate the project’s requested heap within the launch reservation. When a single requested heap exceeds the entire fork pool, one JVM receives that pool. Test JVMs retain their native processor count so executors and concurrency tests work as they do outside Multiplexor.

## Verification

Run the offline check from `MultiplexorApp` with a compatible JDK in `JAVA_HOME`, an installed Gradle executable and JUnit 4.13.2 in the Gradle dependency cache.

```sh
dart run tool/check_gradle_governor.dart /path/to/gradle
dart test --concurrency=1 test/projects/project_admission_test.dart test/projects/project_governor_test.dart
```

The check runs a temporary composite Java build twice, one invocation at a time. It exercises simulated memory pressure, cross-process lock contention, compilation, forked test compilation, JUnit and configuration cache reuse. It removes its scratch files on exit. The [earlier scheduling measurements](../benchmarks/adaptive-builds.md) predate this plugin and do not measure its performance.
