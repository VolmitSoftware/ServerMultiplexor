/// In-memory ring buffers of [MetricSample] history, fed by the injected
/// `captureMetrics` callback (in production, `runtime metrics`) and
/// optionally mirrored to a [TrendStore] for cross-session persistence.
///
/// The dashboard's event loop calls [sweep] on a timer (no [Timer] lives
/// inside this class — scheduling is the caller's job); charts read
/// [history] and [latest]. [seedFromStore] backfills a ring with older,
/// persisted samples once at startup.
library;

import '../runtime_state.dart';
import 'metric_sample.dart';
import 'trend_store.dart';

abstract interface class MonitorMetricsSource {
  Future<void> sweep();
  List<MetricSample> history(String instance);
  MetricSample? latest(String instance);

  /// Forgets every instance not in [instances]: its history, and its trend
  /// file, so a server recreated under the same name starts a clean chart.
  /// Callers pass a complete listing only.
  Future<void> retain(Iterable<String> instances);
}

/// A stopped instance with nothing to chart repeats the same sample every
/// sweep. One is recorded per bucket of this width (the trend rollup's), as
/// well as on every change; see [MetricsSampler.sweep].
const Duration idleSampleBucket = Duration(minutes: 5);

/// Samples every managed instance on each [sweep] and keeps a bounded,
/// oldest-first ring of [MetricSample]s per instance in memory.
class MetricsSampler implements MonitorMetricsSource {
  MetricsSampler({
    required Future<String> Function() captureMetrics,
    TrendStore? store,
    this.ringCapacity = 900,
    DateTime Function()? clock,
  }) : _captureMetrics = captureMetrics,
       _store = store,
       _clock = clock ?? (() => DateTime.now().toUtc());

  /// Maximum number of samples retained per instance's ring. Oldest samples
  /// are evicted first once a ring exceeds this size.
  final int ringCapacity;

  final Future<String> Function() _captureMetrics;
  final TrendStore? _store;
  final DateTime Function() _clock;

  final Map<String, List<MetricSample>> _rings = <String, List<MetricSample>>{};
  final Map<String, MetricSample> _networkBaselines = <String, MetricSample>{};

  /// The last sample each instance recorded for good, and the instances
  /// whose ring ends in an unrecorded idle repeat instead.
  final Map<String, MetricSample> _recorded = <String, MetricSample>{};
  final Set<String> _trailing = <String>{};
  List<String> _instances = <String>[];
  bool _sweeping = false;

  /// True while a [sweep] is in flight. [sweep] uses this as an overlap
  /// guard so a slow `captureMetrics` call never runs concurrently with
  /// itself.
  bool get sweeping => _sweeping;

  /// Instance names present in the most recent sweep, in that sweep's row
  /// order. An instance absent from the latest sweep drops out of this list
  /// even though its ring (see [history]) is retained.
  List<String> get instances => List<String>.unmodifiable(_instances);

  String? lastError;
  DateTime? lastSuccessfulSweep;

  /// Captures one round of metrics, parses each row, and pushes the result
  /// into each instance's ring (and, if a [TrendStore] was supplied, appends
  /// each row to it).
  ///
  /// A stopped instance with no readings is recorded only when something
  /// about it changed or a new [idleSampleBucket] began; repeats in between
  /// leave just the newest one at the end of the ring, so [latest] stays
  /// current while the ring and the trend file stop growing. Charts are
  /// unaffected: a reading-free sample draws nothing, and the recorded one
  /// still ends the run before it.
  ///
  /// Guarded against overlap: if a sweep is already in flight, this returns
  /// immediately without calling `captureMetrics` again. If `captureMetrics`
  /// throws, the error is swallowed, no state changes, and [sweeping] is
  /// still cleared — a broken capture must never take down the dashboard's
  /// event loop.
  @override
  Future<void> sweep() async {
    if (_sweeping) {
      return;
    }
    _sweeping = true;
    try {
      final String raw = await _captureMetrics();
      final DateTime now = _clock();

      final List<MetricSample> parsed = <MetricSample>[];
      for (final String line in raw.split('\n')) {
        if (line.isEmpty) {
          continue;
        }
        final MetricSample? captured = MetricSample.fromMetricsTsv(line, now);
        if (captured != null) {
          final MetricSample sample = captured.withNetworkRatesFrom(
            _networkBaselines[captured.instance],
          );
          parsed.add(sample);
          _networkBaselines[captured.instance] = captured;
        }
      }

      final List<MetricSample> recorded = <MetricSample>[];
      for (final MetricSample sample in parsed) {
        final String instance = sample.instance;
        final List<MetricSample> ring = _rings.putIfAbsent(
          instance,
          () => <MetricSample>[],
        );
        if (_trailing.remove(instance) && ring.isNotEmpty) {
          ring.removeLast();
        }
        ring.add(sample);
        if (_idleRepeat(sample, _recorded[instance])) {
          _trailing.add(instance);
        } else {
          _recorded[instance] = sample;
          recorded.add(sample);
        }
        while (ring.length > ringCapacity) {
          ring.removeAt(0);
        }
      }

      final TrendStore? store = _store;
      if (store != null) {
        for (final MetricSample sample in recorded) {
          await store.append(sample.instance, sample);
        }
      }

      _instances = <String>[
        for (final MetricSample sample in parsed) sample.instance,
      ];
      lastError = null;
      lastSuccessfulSweep = now;
    } catch (error) {
      lastError = error.toString();
    } finally {
      _sweeping = false;
    }
  }

  /// Backfills each named instance's ring with its persisted history from
  /// the [TrendStore], for the given lookback [window]. A no-op when this
  /// sampler has no store.
  ///
  /// Persisted samples are treated as older than whatever is already in the
  /// ring and are prepended ahead of it; a persisted sample sharing an exact
  /// epoch-millis `ts` with a live sample is dropped in favor of the live
  /// one. The merged ring is then trimmed to [ringCapacity], keeping the
  /// newest samples. This never touches [instances] — that list reflects
  /// only [sweep]'s row order.
  Future<void> seedFromStore(
    List<String> instances, {
    required Duration window,
  }) async {
    final TrendStore? store = _store;
    if (store == null) {
      return;
    }
    final DateTime now = _clock();
    for (final String instance in instances) {
      final List<MetricSample> persisted;
      try {
        persisted = await store.read(instance, now: now, window: window);
      } catch (_) {
        // One unreadable file costs that server its old chart, not the
        // whole dashboard.
        continue;
      }
      final List<MetricSample> live = _rings[instance] ?? <MetricSample>[];
      final Set<int> liveTsMs = <int>{
        for (final MetricSample sample in live)
          sample.ts.millisecondsSinceEpoch,
      };

      final List<MetricSample> merged = <MetricSample>[
        for (final MetricSample sample in persisted)
          if (!liveTsMs.contains(sample.ts.millisecondsSinceEpoch)) sample,
        ...live,
      ];

      _rings[instance] = merged.length > ringCapacity
          ? merged.sublist(merged.length - ringCapacity)
          : merged;
    }
  }

  /// Applies the [TrendStore]'s retention policy to each named instance's
  /// file. A no-op when this sampler has no store.
  ///
  /// When the last [sweep] succeeded, [instances] is taken as the complete
  /// listing and the files of every other instance are deleted: without
  /// that, trend files of deleted servers pile up forever.
  ///
  /// Nothing else calls [TrendStore.compactIfNeeded], so without this a
  /// trend file only ever grows: at the dashboard's two-second cadence one
  /// instance writes on the order of ten megabytes a day, all of which the
  /// next session's [seedFromStore] would read back. Call it once per
  /// session, off the frame path — the store itself skips any file still
  /// under [TrendRetention.compactAfterBytes], so the usual cost is one
  /// `stat` per instance.
  ///
  /// Never throws. The store already degrades on [IOException] by disabling
  /// writes, and anything it does not catch is swallowed here for the same
  /// reason [sweep] swallows a failed capture: history is a convenience, and
  /// losing it must not take down the session that was about to be drawn.
  Future<void> compactStore(List<String> instances) async {
    final TrendStore? store = _store;
    if (store == null) {
      return;
    }
    final DateTime now = _clock();
    if (lastSuccessfulSweep != null && lastError == null) {
      await store.deleteOrphans(instances);
    }
    for (final String instance in instances) {
      try {
        await store.compactIfNeeded(instance, now);
      } catch (_) {
        // Trend compaction is best-effort; see the doc comment above.
      }
    }
  }

  @override
  Future<void> retain(Iterable<String> instances) async {
    final Set<String> kept = instances.toSet();
    final List<String> gone = <String>[
      for (final String instance in _rings.keys)
        if (!kept.contains(instance)) instance,
    ];
    for (final String instance in gone) {
      _rings.remove(instance);
      _networkBaselines.remove(instance);
      _recorded.remove(instance);
      _trailing.remove(instance);
      await _store?.delete(instance);
    }
  }

  /// This instance's samples, oldest-first. Empty for an instance that has
  /// never been swept or seeded.
  @override
  List<MetricSample> history(String instance) {
    final List<MetricSample>? ring = _rings[instance];
    if (ring == null) {
      return <MetricSample>[];
    }
    return List<MetricSample>.unmodifiable(ring);
  }

  /// Whether [sample] only repeats [recorded]: both stopped with nothing to
  /// chart, identical apart from the time, and in the same idle bucket.
  static bool _idleRepeat(MetricSample sample, MetricSample? recorded) {
    if (recorded == null ||
        recorded.state != RuntimeState.stopped ||
        _bucket(sample.ts) != _bucket(recorded.ts) ||
        _hasReadings(recorded)) {
      return false;
    }
    return sample.copyWith(ts: recorded.ts).toJsonLine() ==
        recorded.toJsonLine();
  }

  static int _bucket(DateTime ts) =>
      ts.millisecondsSinceEpoch ~/ idleSampleBucket.inMilliseconds;

  static bool _hasReadings(MetricSample sample) =>
      sample.tps != null ||
      sample.cpuPercent != null ||
      sample.rssBytes != null ||
      sample.players != null ||
      sample.latencyMs != null ||
      sample.uptimeSeconds != null ||
      sample.networkRxBytesPerSecond != null ||
      sample.networkTxBytesPerSecond != null ||
      sample.networkRxPacketsPerSecond != null ||
      sample.networkTxPacketsPerSecond != null;

  /// The most recent sample for this instance, or null if it has none.
  @override
  MetricSample? latest(String instance) {
    final List<MetricSample>? ring = _rings[instance];
    if (ring == null || ring.isEmpty) {
      return null;
    }
    return ring.last;
  }
}
