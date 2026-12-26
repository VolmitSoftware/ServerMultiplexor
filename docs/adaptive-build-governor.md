# Live build scheduling in Multiplexor

Multiplexor decides how many builds run at once and how many cores and how much memory each one gets. Projects declare what to build. They have no say in how it is sized.

## Operator controls

Press `p` on the main screen for Projects, then `p` for Limits. The same settings are available from the workspace CLI. They persist across dashboard exits and worker restarts.

| Action | Limits key | CLI |
|---|---|---|
| Clear manual limits and use available resources | `a` | `./multiplexor projects limits --auto` |
| Run one build at a time | `w` | `./multiplexor projects limits --mode quiet` |
| Hold new builds and let open ones finish | `h` | `./multiplexor projects limits --mode hold` |
| Resume automatic scheduling | `r` | `./multiplexor projects limits --mode auto` |
| Inspect the live decision | | `./multiplexor projects limits --json` |

Press `z` on the main screen to resume a held queue. Hold applies to every new Gradle launch, including metadata reads. Cancellation still works. A scan that needs Gradle while held reports that it requires a resume.

Automatic scheduling is the default and stores no numbers. The jobs, memory and worker counts that `projects limits` prints then reflect the detected hardware. Manual ceilings from `--jobs`, `--memory` and `--workers` are hard limits. The disk-cache setting is independent.

## How builds share the machine

An open build reserves the cores it was given. All open builds together never reserve more than the machine has free, so the queue finishes builds instead of opening more of them.

The free cores are the host cores, minus what other programs use, minus one core for whoever sits at the machine. Multiplexor averages both over ten seconds. Test servers, browsers and IDEs count as other programs.

A target that was built before gets the cores it used last time plus a quarter. It has at least two. A new target gets the square root of the core count, rounded up, which is five on an 18-core machine. Cores that no other waiting target could use go to the builds that are starting, so a single target can have the whole machine. A new target keeps everything it was given for 30 seconds. After that it only reserves what it uses.

Cores can stay idle while every open build waits for downloads or disks. When that lasts, and the load average agrees, one more build starts every 30 seconds until the reservation reaches one and a half times the free cores.

Builds start only once every target of the run has been checked for a reusable result. Otherwise the first one would take all the cores.

One build always runs, however busy the machine is, unless builds are on hold, memory is under pressure or macOS reports a critical temperature.

### Memory

The scheduler keeps the last five builds of each target. It reserves the highest memory use among them plus a quarter, with at least 1 GiB to spare. A new target reserves 1.5 GiB per core and at least 4 GiB. One eighth of physical memory, up to 2 GiB, stays free for the desktop.

Heap ceilings start at 6 GiB for Gradle and 4 GiB for each test JVM, or less if the memory is not there. If a build runs out of memory, Multiplexor doubles its heaps and tries once more. Later builds of that target start with the larger heaps for as long as they need them.

A target that has waited ten seconds for memory gets the next memory that frees up. Smaller targets keep starting in the meantime if they leave enough for it.

### Pausing

Builds that are already open can still crowd the machine, for example when a server starts next to them. The newest build then stops at its next task and waits. If the machine is still crowded ten seconds later, the next newest one follows. Once there is room, the oldest paused build resumes first. The oldest open build never pauses.

A running task is never interrupted, so a long test task finishes before its build pauses. Waiting does not count towards task timeouts.

| Signal | Effect |
|---|---|
| Granted cores exceed the free ones, no idle cores, load average above 1.25 per core | Pause the newest build |
| Memory pressure reported by the OS | Start nothing and pause the newest build |
| macOS thermal state serious | Open no further build and pause the newest one |
| macOS thermal state critical | Start nothing and pause the newest build |
| Local server with players below 19 TPS | The same as a serious thermal state for one minute, then ignored until it recovers to 19.5 |

The dashboard publishes the TPS reading. The scheduler opens no server connections of its own, and everything else works with the dashboard closed.

## Reading the dashboard

Projects shows the reason builds are held back, the open and paused targets, and the reserved cores out of the free ones. A paused target has its own state. The worker heartbeat gives the CLI the same information.

- `cores` is what builds may use together. `coresUsed` is what the open ones reserve.
- `otherCores` and `idleCores` are the measured averages.
- `paused` lists the builds that wait at a task.
- `reason` and `waiting` explain why targets are queued: `waiting for cores`, `waiting for memory`, `waiting for other programs`, `machine busy`, `manual limit`, `workspace in use`, `disk space`, `dependency`, `new builds on hold`, `memory pressure`, `thermal pressure`, `low server TPS` or `quiet`.

The target log contains `MULTIPLEXOR_PAUSED` and `MULTIPLEXOR_RESUMED`. Gradle groups the output of a task, so these lines can arrive late.

## What Multiplexor overrides

The [bundled plugin](../MultiplexorApp/lib/services/projects/project_gradle_plugin.dart) reaches every managed target through a generated init script. Gradle runs outside Multiplexor never load it. It replaces these settings of a project:

- Gradle workers, parallel mode, priority, daemon heap, garbage collector and other `-X` flags of the daemon
- number and heap of test JVMs, garbage collector threads and visible processors in test and compiler JVMs
- compiler memory
- Kotlin daemon settings, because Kotlin compiles inside the Gradle process

It keeps system properties, module opens and encodings, since builds need those to work. `memoryMiB` and `workers` in a target declaration have no meaning.

Nested Gradle builds get the same treatment when the outer build passes on its init scripts, its worker count and the `org.gradle.jvmargs` property.

Test JVMs see the real processor count, so executors and concurrency tests work as they do outside Multiplexor. On macOS all build JVMs run with `apple.awt.UIElement=true`, which lets Swing tests use the display without taking the focus.

The plugin reads the worker heartbeat before each task. If the heartbeat is missing or older than 15 seconds, the build continues, because nobody would resume it. The live state stays out of the build fingerprint. The plugin code itself is part of it, so a plugin change causes a one-time cache miss.

`projects build --skip-tests` adds a second init script that disables every Gradle Test task. A nested Gradle build only skips its tests if the project passes init scripts on to it. Tests still compile, and other checks still run. The job, the kept artifacts and each delivery carry `untested`. A normal build never reuses an untested one.

## Reuse

An unchanged target takes its last build without waiting for CPU or memory. The fingerprint covers sources, commits, tags, dependencies and tools. It cannot see what a remote SNAPSHOT or changing module contains, so a target only qualifies when no build file in its sources names one, a dynamic version, a download or an environment variable. Otherwise the job records the first such file as `reuseBlockedBy` and Gradle runs. `--changed` reuses on the fingerprint alone. `--rebuild` always runs Gradle.

A build from another source folder of the same project also counts, unless a build script reads branch names.

## Timings

Each job in `projects status` lists `phaseSeconds` for `queue`, `sync`, `git`, `gradle`, `collect` and `deliver`. `waitSeconds` splits the queue time by reason. `peakMemoryMiB`, `typicalCores` and `allocation` show what the build used and what it was given. The run lists its own `queue` and `prepare` time.

## Verification

Run the offline check from `MultiplexorApp` with a compatible JDK in `JAVA_HOME`, an installed Gradle executable and JUnit 4.13.2 in the Gradle dependency cache.

```sh
dart run tool/check_gradle_governor.dart /path/to/gradle
dart test --concurrency=1 test/projects/project_admission_test.dart test/projects/project_governor_test.dart
```

The check builds a small composite Java project that asks for its own memory and forks. It covers pausing at a task, timeouts while paused, heaps and forks, the configuration cache, skipped tests and a missing coordinator. It removes its scratch files on exit. The [earlier scheduling measurements](../benchmarks/adaptive-builds.md) predate this scheduler.
