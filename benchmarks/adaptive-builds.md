# Adaptive build measurements

Apple M5 Max, 18 logical CPUs, 128 GiB RAM, macOS arm64. The baseline used revision 0bb1f97 with the saved 8-job, 51,200-MiB, 16-worker policy. Both policies used the same Multiplexor workspace, Gradle cache and local packaging mode. Each row is one observation on a shared desktop.

| Workload | Policy | Queue time (s) | Mean host CPU | Peak tree RSS (MiB) | Swap growth (MiB) | Failed targets |
|---|---|---:|---:|---:|---:|---:|
| Cold workspace, first rollout | baseline | 42.9 | 46.0% | 3210 | 0 | 0 |
| Cold workspace, first rollout | auto | 101.3 | 38.7% | 6445 | 0 | 0 |
| Warm workspace | baseline | 25.9 | 57.8% | 2139 | 0 | 0 |
| Warm workspace | auto | 24.3 | 56.1% | 2676 | 0 | 0 |
| Cold workspace, primed Gradle cache | baseline | 72.1 | 53.8% | 3207 | 0 | 0 |
| Cold workspace, primed Gradle cache | auto | 31.5 | 64.5% | 3304 | 0 | 0 |
| Gloss API only | baseline | 7.8 | 42.9% | 695 | 0 | 0 |
| Gloss API only | auto | 8.6 | 46.0% | 735 | 0 | 0 |
| CPU fixture | baseline | 37.4 | 49.0% | 556 | 0 | 0 |
| CPU fixture | auto | 8.9 | 79.3% | 515 | 0 | 0 |
| Extended CPU fixture | auto | 40.5 | 87.2% | 520 | 0 | 0 |

The queue built four VolmLib native targets (native-common, v1-21-r7, v26-1-r1 and v26-2-r1). A second run requested the Gloss API one second after submission. Separate branch names gave each policy fresh target workspaces at matching commits. Warm runs repeated the request. The primed-cache comparison used fresh target workspaces after both policies had populated the shared Gradle task cache. During the initial rollout the changed Gradle test settings incurred cache misses. The results depend on cache state and other desktop activity.

Wall time covers first submission through last completion. Two-second samples use Mach host CPU tick deltas, the summed RSS of the coordinator and its descendants, and system swap usage. Host CPU includes other processes, summed RSS can count shared pages more than once, and peaks between samples can be higher. [Raw samples](adaptive-build-samples.csv)

The CPU fixture ran 32 independent Gradle subprojects. Each task performed 1.3 billion iterations of a dependent integer XOR/shift loop, increased to 6.5 billion on the extended run. Auto assigned 18 workers to the single Gradle target. The extended fixture recorded each task’s start and finish.
Across the 22.5 seconds bracketed by samples inside that task-execution window, mean host CPU was **99.9%**.

## Checkout and isolation

A 5,002-file repository changed one tracked file. The original checkout took 706 ms initially and 486 ms on update. The sparse clone took 750 ms initially and 284 ms on update. It preserved an untouched file’s modification time and materialized the project and declared input. The original rewrote the untouched file.

A separate third-party compiler comparison built the main Java sources of JSON-java at commit 66163bfe4b14afbef54b4cc0512c7693b384aca1 using javac with release 8. Two macOS JDK 25 runs took 0.72 s and 0.81 s. Two network-disabled Temurin 25 containers with read-only source and mounted output took 1.31 s and 1.13 s, including container startup and excluding the image download. The standard Gradle workflow uses the native backend.
