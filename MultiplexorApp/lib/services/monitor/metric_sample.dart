import 'dart:convert';

import '../runtime_state.dart';

/// One sampled reading of one managed server instance, as consumed by the
/// monitoring dashboard.
///
/// Every metric field is nullable by design: missing data stays null (and
/// renders as "n/a" downstream) rather than being fabricated as zero.
///
/// One field is not what its name suggests: [cpuPercent] comes from BSD
/// `ps %cpu`, which reports CPU time over the whole life of the process
/// divided by its elapsed run time — a lifetime average, not an
/// instantaneous reading. A long-lived server that spiked an hour ago and is
/// idle now still reports the raised average, and a busy server that only
/// just started reports a low one. Read the CPU series as a trend, not as a
/// live load meter.
class MetricSample {
  const MetricSample({
    required this.ts,
    required this.instance,
    required this.state,
    this.port,
    this.players,
    this.maxPlayers,
    this.tps,
    this.latencyMs,
    this.cpuPercent,
    this.rssBytes,
    this.diskBytes,
    this.networkRxBytes,
    this.networkTxBytes,
    this.networkRxPackets,
    this.networkTxPackets,
    this.networkRxBytesPerSecond,
    this.networkTxBytesPerSecond,
    this.networkRxPacketsPerSecond,
    this.networkTxPacketsPerSecond,
    this.memoryLimitBytes,
    this.diskLimitBytes,
    this.uptimeSeconds,
    this.version,
    this.logPath,
  });

  final DateTime ts;
  final String instance;
  final RuntimeState state;
  final int? port;
  final int? players;
  final int? maxPlayers;
  final double? tps;
  final int? latencyMs;
  final double? cpuPercent;
  final int? rssBytes;
  final int? diskBytes;
  final int? networkRxBytes;
  final int? networkTxBytes;
  final int? networkRxPackets;
  final int? networkTxPackets;
  final double? networkRxBytesPerSecond;
  final double? networkTxBytesPerSecond;
  final double? networkRxPacketsPerSecond;
  final double? networkTxPacketsPerSecond;
  final int? memoryLimitBytes;
  final int? diskLimitBytes;
  final int? uptimeSeconds;
  final String? version;
  final String? logPath;

  /// Serializes this sample to a single-line, compact JSON string. Epoch
  /// milliseconds for [ts]; null-valued fields are omitted from the map.
  String toJsonLine() {
    final Map<String, Object> json = <String, Object>{
      'ts': ts.millisecondsSinceEpoch,
      'instance': instance,
      'state': state.name,
    };
    final int? port = this.port;
    if (port != null) {
      json['port'] = port;
    }
    final int? players = this.players;
    if (players != null) {
      json['players'] = players;
    }
    final int? maxPlayers = this.maxPlayers;
    if (maxPlayers != null) {
      json['maxPlayers'] = maxPlayers;
    }
    final double? tps = this.tps;
    if (tps != null) {
      json['tps'] = tps;
    }
    final int? latencyMs = this.latencyMs;
    if (latencyMs != null) {
      json['latencyMs'] = latencyMs;
    }
    final double? cpuPercent = this.cpuPercent;
    if (cpuPercent != null) {
      json['cpuPercent'] = cpuPercent;
    }
    final int? rssBytes = this.rssBytes;
    if (rssBytes != null) {
      json['rssBytes'] = rssBytes;
    }
    final int? diskBytes = this.diskBytes;
    if (diskBytes != null) {
      json['diskBytes'] = diskBytes;
    }
    final int? networkRxBytes = this.networkRxBytes;
    if (networkRxBytes != null) {
      json['networkRxBytes'] = networkRxBytes;
    }
    final int? networkTxBytes = this.networkTxBytes;
    if (networkTxBytes != null) {
      json['networkTxBytes'] = networkTxBytes;
    }
    final int? networkRxPackets = this.networkRxPackets;
    if (networkRxPackets != null) {
      json['networkRxPackets'] = networkRxPackets;
    }
    final int? networkTxPackets = this.networkTxPackets;
    if (networkTxPackets != null) {
      json['networkTxPackets'] = networkTxPackets;
    }
    final double? networkRxBytesPerSecond = this.networkRxBytesPerSecond;
    if (networkRxBytesPerSecond != null) {
      json['networkRxBytesPerSecond'] = networkRxBytesPerSecond;
    }
    final double? networkTxBytesPerSecond = this.networkTxBytesPerSecond;
    if (networkTxBytesPerSecond != null) {
      json['networkTxBytesPerSecond'] = networkTxBytesPerSecond;
    }
    final double? networkRxPacketsPerSecond = this.networkRxPacketsPerSecond;
    if (networkRxPacketsPerSecond != null) {
      json['networkRxPacketsPerSecond'] = networkRxPacketsPerSecond;
    }
    final double? networkTxPacketsPerSecond = this.networkTxPacketsPerSecond;
    if (networkTxPacketsPerSecond != null) {
      json['networkTxPacketsPerSecond'] = networkTxPacketsPerSecond;
    }
    final int? memoryLimitBytes = this.memoryLimitBytes;
    if (memoryLimitBytes != null) {
      json['memoryLimitBytes'] = memoryLimitBytes;
    }
    final int? diskLimitBytes = this.diskLimitBytes;
    if (diskLimitBytes != null) {
      json['diskLimitBytes'] = diskLimitBytes;
    }
    final int? uptimeSeconds = this.uptimeSeconds;
    if (uptimeSeconds != null) {
      json['uptimeSeconds'] = uptimeSeconds;
    }
    final String? version = this.version;
    if (version != null) {
      json['version'] = version;
    }
    final String? logPath = this.logPath;
    if (logPath != null) {
      json['logPath'] = logPath;
    }
    return jsonEncode(json);
  }

  /// Parses a line previously produced by [toJsonLine]. Returns null on
  /// malformed JSON, non-object JSON, or a missing/invalid `ts`, `instance`,
  /// or `state`. Missing optional keys are tolerated; numeric fields accept
  /// either JSON ints or doubles and are coerced to the declared type.
  static MetricSample? fromJsonLine(String line) {
    final Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic>) {
      return null;
    }

    final Object? tsRaw = decoded['ts'];
    final Object? instanceRaw = decoded['instance'];
    final Object? stateRaw = decoded['state'];
    if (tsRaw is! num || instanceRaw is! String || stateRaw is! String) {
      return null;
    }
    // A torn or corrupted line can still parse as JSON with a timestamp no
    // DateTime can hold; that line is skipped like any other bad one.
    if (!tsRaw.isFinite || tsRaw.abs() > _maxEpochMilliseconds) {
      return null;
    }
    final RuntimeState? state = _runtimeStateFromName(stateRaw);
    if (state == null) {
      return null;
    }

    return MetricSample(
      ts: DateTime.fromMillisecondsSinceEpoch(tsRaw.toInt(), isUtc: true),
      instance: instanceRaw,
      state: state,
      port: _jsonToInt(decoded['port']),
      players: _jsonToInt(decoded['players']),
      maxPlayers: _jsonToInt(decoded['maxPlayers']),
      tps: _jsonToDouble(decoded['tps']),
      latencyMs: _jsonToInt(decoded['latencyMs']),
      cpuPercent: _jsonToDouble(decoded['cpuPercent']),
      rssBytes: _jsonToInt(decoded['rssBytes']),
      diskBytes: _jsonToInt(decoded['diskBytes']),
      networkRxBytes: _jsonToInt(decoded['networkRxBytes']),
      networkTxBytes: _jsonToInt(decoded['networkTxBytes']),
      networkRxPackets: _jsonToInt(decoded['networkRxPackets']),
      networkTxPackets: _jsonToInt(decoded['networkTxPackets']),
      networkRxBytesPerSecond: _jsonToDouble(
        decoded['networkRxBytesPerSecond'],
      ),
      networkTxBytesPerSecond: _jsonToDouble(
        decoded['networkTxBytesPerSecond'],
      ),
      networkRxPacketsPerSecond: _jsonToDouble(
        decoded['networkRxPacketsPerSecond'],
      ),
      networkTxPacketsPerSecond: _jsonToDouble(
        decoded['networkTxPacketsPerSecond'],
      ),
      memoryLimitBytes: _jsonToInt(decoded['memoryLimitBytes']),
      diskLimitBytes: _jsonToInt(decoded['diskLimitBytes']),
      uptimeSeconds: _jsonToInt(decoded['uptimeSeconds']),
      version: decoded['version'] is String
          ? decoded['version'] as String
          : null,
      logPath: decoded['logPath'] is String
          ? decoded['logPath'] as String
          : null,
    );
  }

  /// Parses one row of the extended `runtime metrics` TSV output:
  /// `name state port locked players max version tps isolated
  /// uptimeSeconds cpuPercent rssBytes logPath latencyMs diskBytes
  /// networkRxBytes networkTxBytes memoryLimitBytes diskLimitBytes
  /// networkRxPackets networkTxPackets`,
  /// tab-separated,
  /// `-` marking a null cell.
  ///
  /// `locked` and `isolated` are read but not stored on [MetricSample] (the
  /// wizard reads lock/isolation state elsewhere). [ts] is stamped from
  /// [now]. Returns null when there are fewer than 9 columns, the name is
  /// empty, or the state column doesn't match a known [RuntimeState].
  ///
  /// Shorter rows are read as far as they go, so an older writer's output
  /// still parses: 9-12 columns leave every metrics-only field null, and 13
  /// columns (the format before ping latency was carried) leave
  /// [latencyMs] null rather than fabricating a round trip. Remote resource
  /// and local packet-counter columns are append-only so older writers remain
  /// compatible.
  static MetricSample? fromMetricsTsv(String line, DateTime now) {
    final List<String> cols = line.split('\t');
    if (cols.length < 9) {
      return null;
    }

    final String name = cols[0];
    if (name.isEmpty) {
      return null;
    }
    final RuntimeState? state = _runtimeStateFromName(cols[1]);
    if (state == null) {
      return null;
    }

    int? uptimeSeconds;
    double? cpuPercent;
    int? rssBytes;
    String? logPath;
    if (cols.length >= 13) {
      uptimeSeconds = _tsvInt(cols[9]);
      cpuPercent = _tsvDouble(cols[10]);
      rssBytes = _tsvInt(cols[11]);
      logPath = _tsvString(cols[12]);
    }
    final int? latencyMs = cols.length >= 14 ? _tsvInt(cols[13]) : null;

    return MetricSample(
      ts: now,
      instance: name,
      state: state,
      port: _tsvInt(cols[2]),
      players: _tsvInt(cols[4]),
      maxPlayers: _tsvInt(cols[5]),
      version: _tsvString(cols[6]),
      tps: _tsvDouble(cols[7]),
      latencyMs: latencyMs,
      uptimeSeconds: uptimeSeconds,
      cpuPercent: cpuPercent,
      rssBytes: rssBytes,
      diskBytes: cols.length >= 15 ? _tsvInt(cols[14]) : null,
      networkRxBytes: cols.length >= 16 ? _tsvInt(cols[15]) : null,
      networkTxBytes: cols.length >= 17 ? _tsvInt(cols[16]) : null,
      memoryLimitBytes: cols.length >= 18 ? _tsvInt(cols[17]) : null,
      diskLimitBytes: cols.length >= 19 ? _tsvInt(cols[18]) : null,
      networkRxPackets: cols.length >= 20 ? _tsvInt(cols[19]) : null,
      networkTxPackets: cols.length >= 21 ? _tsvInt(cols[20]) : null,
      logPath: logPath,
    );
  }

  /// Returns a copy with the given fields replaced. Only the fields that
  /// change across a live poll are settable; everything else carries over
  /// unchanged.
  MetricSample copyWith({
    DateTime? ts,
    double? tps,
    double? cpuPercent,
    int? rssBytes,
    int? players,
  }) {
    return MetricSample(
      ts: ts ?? this.ts,
      instance: instance,
      state: state,
      port: port,
      players: players ?? this.players,
      maxPlayers: maxPlayers,
      tps: tps ?? this.tps,
      latencyMs: latencyMs,
      cpuPercent: cpuPercent ?? this.cpuPercent,
      rssBytes: rssBytes ?? this.rssBytes,
      diskBytes: diskBytes,
      networkRxBytes: networkRxBytes,
      networkTxBytes: networkTxBytes,
      networkRxPackets: networkRxPackets,
      networkTxPackets: networkTxPackets,
      networkRxBytesPerSecond: networkRxBytesPerSecond,
      networkTxBytesPerSecond: networkTxBytesPerSecond,
      networkRxPacketsPerSecond: networkRxPacketsPerSecond,
      networkTxPacketsPerSecond: networkTxPacketsPerSecond,
      memoryLimitBytes: memoryLimitBytes,
      diskLimitBytes: diskLimitBytes,
      uptimeSeconds: uptimeSeconds,
      version: version,
      logPath: logPath,
    );
  }

  /// Returns this reading with rates derived from the previous cumulative
  /// network counters. The first reading, a non-positive interval, a missing
  /// counter, or a counter reset stays unavailable instead of becoming a
  /// fabricated zero or a negative rate.
  MetricSample withNetworkRatesFrom(MetricSample? previous) {
    final MetricSample? baseline = previous?.instance == instance
        ? previous
        : null;
    final int elapsedMicros = baseline == null
        ? 0
        : ts.difference(baseline.ts).inMicroseconds;
    final bool restarted =
        baseline?.uptimeSeconds != null &&
        uptimeSeconds != null &&
        uptimeSeconds! < baseline!.uptimeSeconds!;
    return MetricSample(
      ts: ts,
      instance: instance,
      state: state,
      port: port,
      players: players,
      maxPlayers: maxPlayers,
      tps: tps,
      latencyMs: latencyMs,
      cpuPercent: cpuPercent,
      rssBytes: rssBytes,
      diskBytes: diskBytes,
      networkRxBytes: networkRxBytes,
      networkTxBytes: networkTxBytes,
      networkRxPackets: networkRxPackets,
      networkTxPackets: networkTxPackets,
      networkRxBytesPerSecond: restarted
          ? null
          : _counterRate(
              baseline?.networkRxBytes,
              networkRxBytes,
              elapsedMicros,
            ),
      networkTxBytesPerSecond: restarted
          ? null
          : _counterRate(
              baseline?.networkTxBytes,
              networkTxBytes,
              elapsedMicros,
            ),
      networkRxPacketsPerSecond: restarted
          ? null
          : _counterRate(
              baseline?.networkRxPackets,
              networkRxPackets,
              elapsedMicros,
            ),
      networkTxPacketsPerSecond: restarted
          ? null
          : _counterRate(
              baseline?.networkTxPackets,
              networkTxPackets,
              elapsedMicros,
            ),
      memoryLimitBytes: memoryLimitBytes,
      diskLimitBytes: diskLimitBytes,
      uptimeSeconds: uptimeSeconds,
      version: version,
      logPath: logPath,
    );
  }
}

double? _counterRate(int? previous, int? current, int elapsedMicros) {
  if (previous == null || current == null || elapsedMicros <= 0) {
    return null;
  }
  final int delta = current - previous;
  if (delta < 0) {
    return null;
  }
  return delta * Duration.microsecondsPerSecond / elapsedMicros;
}

/// One `ps` reading for a single process: resident set size and CPU percent.
///
/// [cpuPercent] is BSD `%cpu` — a lifetime average over the process's whole
/// run, not an instantaneous sample. See [MetricSample].
class PsStat {
  const PsStat({required this.rssBytes, required this.cpuPercent});

  final int rssBytes;
  final double cpuPercent;
}

/// Cumulative network counters for one process, as reported by macOS
/// `nettop`. These are deliberately counters rather than rates: the monitor
/// sampler owns the timestamps and derives rates from consecutive sweeps.
class ProcessNetworkCounters {
  const ProcessNetworkCounters({
    required this.rxBytes,
    required this.txBytes,
    required this.rxPackets,
    required this.txPackets,
  });

  final int rxBytes;
  final int txBytes;
  final int rxPackets;
  final int txPackets;
}

/// Parses `nettop -L 1 -P -n -x -J ...` CSV output by header name. `nettop`
/// does not preserve the requested `-J` field order, so fixed column indexes
/// would silently swap packets and bytes on some macOS releases.
Map<int, ProcessNetworkCounters> parseNettopOutput(String stdout) {
  final List<String> lines = stdout
      .split('\n')
      .map((String line) => line.trim())
      .where((String line) => line.isNotEmpty)
      .toList(growable: false);
  if (lines.length < 2) {
    return <int, ProcessNetworkCounters>{};
  }
  final List<String> headers = lines.first.split(',');
  final int rxBytesIndex = headers.indexOf('bytes_in');
  final int txBytesIndex = headers.indexOf('bytes_out');
  final int rxPacketsIndex = headers.indexOf('packets_in');
  final int txPacketsIndex = headers.indexOf('packets_out');
  if (<int>[
    rxBytesIndex,
    txBytesIndex,
    rxPacketsIndex,
    txPacketsIndex,
  ].any((int index) => index < 0)) {
    return <int, ProcessNetworkCounters>{};
  }

  final Map<int, ProcessNetworkCounters> result =
      <int, ProcessNetworkCounters>{};
  final RegExp pidSuffix = RegExp(r'\.(\d+)$');
  for (final String line in lines.skip(1)) {
    final List<String> cells = line.split(',');
    final int largestIndex = <int>[
      rxBytesIndex,
      txBytesIndex,
      rxPacketsIndex,
      txPacketsIndex,
    ].reduce((int left, int right) => left > right ? left : right);
    if (cells.length <= largestIndex) {
      continue;
    }
    final RegExpMatch? pidMatch = pidSuffix.firstMatch(cells.first);
    final int? pid = pidMatch == null ? null : int.tryParse(pidMatch.group(1)!);
    final int? rxBytes = int.tryParse(cells[rxBytesIndex]);
    final int? txBytes = int.tryParse(cells[txBytesIndex]);
    final int? rxPackets = int.tryParse(cells[rxPacketsIndex]);
    final int? txPackets = int.tryParse(cells[txPacketsIndex]);
    if (pid == null ||
        rxBytes == null ||
        txBytes == null ||
        rxPackets == null ||
        txPackets == null) {
      continue;
    }
    result[pid] = ProcessNetworkCounters(
      rxBytes: rxBytes,
      txBytes: txBytes,
      rxPackets: rxPackets,
      txPackets: txPackets,
    );
  }
  return result;
}

/// Builds one batched macOS `nettop` query for [pids].
List<String> nettopArgsForPids(List<int> pids) {
  if (pids.isEmpty) {
    return <String>[];
  }
  final List<String> args = <String>[
    '-L',
    '1',
    '-P',
    '-n',
    '-x',
    '-J',
    'bytes_in,bytes_out,packets_in,packets_out',
  ];
  for (final int pid in pids) {
    args
      ..add('-p')
      ..add('$pid');
  }
  return args;
}

/// Parses the output of `ps -o pid=,rss=,%cpu= -p <pid> ...` (see
/// [psArgsForPids]): one process per line, whitespace-separated `pid
/// rss-in-KiB %cpu`. `rss` is converted from KiB to bytes. Lines with the
/// wrong field count or non-numeric fields are skipped. When a pid repeats,
/// the last matching line wins. Empty or whitespace-only input yields an
/// empty map.
Map<int, PsStat> parsePsOutput(String stdout) {
  final Map<int, PsStat> result = <int, PsStat>{};
  for (final String rawLine in stdout.split('\n')) {
    final String line = rawLine.trim();
    if (line.isEmpty) {
      continue;
    }
    final List<String> parts = line.split(RegExp(r'\s+'));
    if (parts.length != 3) {
      continue;
    }
    final int? pid = int.tryParse(parts[0]);
    final int? rssKib = int.tryParse(parts[1]);
    final double? cpuPercent = double.tryParse(parts[2]);
    if (pid == null || rssKib == null || cpuPercent == null) {
      continue;
    }
    result[pid] = PsStat(rssBytes: rssKib * 1024, cpuPercent: cpuPercent);
  }
  return result;
}

/// Builds the `ps` argument list for sampling the given [pids]:
/// `-o pid=,rss=,%cpu= -p <pid1> -p <pid2> ...`. Empty [pids] yields an
/// empty argument list (nothing to sample).
List<String> psArgsForPids(List<int> pids) {
  if (pids.isEmpty) {
    return <String>[];
  }
  final List<String> args = <String>['-o', 'pid=,rss=,%cpu='];
  for (final int pid in pids) {
    args
      ..add('-p')
      ..add('$pid');
  }
  return args;
}

/// Renders one row of the extended `runtime metrics` TSV — the exact
/// inverse of [MetricSample.fromMetricsTsv]. Columns, in order:
/// `name state port locked players max version tps isolated uptimeSeconds
/// cpuPercent rssBytes logPath latencyMs diskBytes networkRxBytes
/// networkTxBytes memoryLimitBytes diskLimitBytes networkRxPackets
/// networkTxPackets`.
///
/// Every unavailable value renders as `-`, never as a zero. [tps] and
/// [cpuPercent] render with one decimal place. [version] and [logPath] are
/// treated as unavailable when blank, and any tab or newline they contain is
/// replaced with a space so a single row can never span or split columns.
///
/// New columns are only ever appended: a reader written against a shorter
/// row must keep parsing this one (see [MetricSample.fromMetricsTsv]).
String metricsTsvRow({
  required String name,
  required RuntimeState state,
  required bool locked,
  required bool isolated,
  int? port,
  int? players,
  int? maxPlayers,
  String? version,
  double? tps,
  int? uptimeSeconds,
  double? cpuPercent,
  int? rssBytes,
  String? logPath,
  int? latencyMs,
  int? diskBytes,
  int? networkRxBytes,
  int? networkTxBytes,
  int? memoryLimitBytes,
  int? diskLimitBytes,
  int? networkRxPackets,
  int? networkTxPackets,
}) {
  return <String>[
    _tsvSanitize(name),
    state.name,
    _tsvNumberCell(port),
    locked ? 'locked' : 'unlocked',
    _tsvNumberCell(players),
    _tsvNumberCell(maxPlayers),
    _tsvTextCell(version),
    _tsvDecimalCell(tps),
    isolated ? 'isolated' : 'shared',
    _tsvNumberCell(uptimeSeconds),
    _tsvDecimalCell(cpuPercent),
    _tsvNumberCell(rssBytes),
    _tsvTextCell(logPath),
    _tsvNumberCell(latencyMs),
    _tsvNumberCell(diskBytes),
    _tsvNumberCell(networkRxBytes),
    _tsvNumberCell(networkTxBytes),
    _tsvNumberCell(memoryLimitBytes),
    _tsvNumberCell(diskLimitBytes),
    _tsvNumberCell(networkRxPackets),
    _tsvNumberCell(networkTxPackets),
  ].join('\t');
}

/// The network unit that is actually present in a sample history. Packet
/// rates win when true packet counters exist; otherwise byte throughput is
/// used. Byte deltas are never mislabeled as packets.
enum NetworkRateUnit { packetsPerSecond, bytesPerSecond }

NetworkRateUnit? preferredNetworkRateUnit(Iterable<MetricSample> samples) {
  bool hasBytes = false;
  for (final MetricSample sample in samples) {
    if (sample.networkRxPacketsPerSecond != null ||
        sample.networkTxPacketsPerSecond != null) {
      return NetworkRateUnit.packetsPerSecond;
    }
    if (sample.networkRxBytesPerSecond != null ||
        sample.networkTxBytesPerSecond != null) {
      hasBytes = true;
    }
  }
  return hasBytes ? NetworkRateUnit.bytesPerSecond : null;
}

double? networkRxRate(MetricSample sample, NetworkRateUnit? unit) =>
    switch (unit) {
      NetworkRateUnit.packetsPerSecond => sample.networkRxPacketsPerSecond,
      NetworkRateUnit.bytesPerSecond => sample.networkRxBytesPerSecond,
      null => null,
    };

double? networkTxRate(MetricSample sample, NetworkRateUnit? unit) =>
    switch (unit) {
      NetworkRateUnit.packetsPerSecond => sample.networkTxPacketsPerSecond,
      NetworkRateUnit.bytesPerSecond => sample.networkTxBytesPerSecond,
      null => null,
    };

/// The two per-instance booleans the dashboard needs but [MetricSample] does
/// not carry: whether the instance is locked (delete and factory reset are
/// blocked) and whether it is isolated from shared dropins.
///
/// They ride alongside the samples rather than on them because they are
/// workspace facts, not readings: they do not change between sweeps and
/// nothing charts them. The modal card is their only consumer.
///
/// They live here, beside the parser that reads them out of the metrics TSV,
/// rather than beside the snapshot that carries them: the frame library
/// already imports this one, and putting them there made the two import each
/// other.
class InstanceFlags {
  const InstanceFlags({required this.locked, required this.isolated});

  final bool locked;
  final bool isolated;
}

/// The lock and isolation flags carried by one row of the `runtime metrics`
/// TSV — the two columns [MetricSample.fromMetricsTsv] deliberately drops
/// (column 4, `locked`/`unlocked`, and column 9, `isolated`/`shared`).
///
/// Returns null for anything that is not a well-formed row: fewer than the 9
/// columns that carry both flags, or a token in either column that is not one
/// of the two words that column can hold. A row is either trusted for both
/// flags or not trusted at all — guessing would silently offer LOCK on a
/// locked instance.
///
/// The instance name is not returned: see [metricsTsvFlagsByInstance] for the
/// keyed form.
InstanceFlags? metricsTsvFlags(String line) {
  final List<String> cols = line.split('\t');
  if (cols.length < 9) {
    return null;
  }
  final bool? locked = switch (cols[3]) {
    'locked' => true,
    'unlocked' => false,
    _ => null,
  };
  final bool? isolated = switch (cols[8]) {
    'isolated' => true,
    'shared' => false,
    _ => null,
  };
  if (locked == null || isolated == null) {
    return null;
  }
  return InstanceFlags(locked: locked, isolated: isolated);
}

/// Every instance's flags from a whole `runtime metrics` capture, keyed by
/// instance name and in row order.
///
/// Rows [metricsTsvFlags] rejects are skipped, as are rows with an empty
/// name. That is *nearly* the set [MetricSample.fromMetricsTsv] accepts —
/// both need 9 columns and a non-empty name — but the two validate different
/// cells, so the sets are not identical: a row with an unreadable state name
/// yields flags but no sample, and a row with an unexpected lock or
/// isolation token yields a sample but no flags. Either way the instance is
/// still listed by the sampler; it simply falls back to the snapshot's
/// default flags for that sweep. A repeated name keeps the last row.
Map<String, InstanceFlags> metricsTsvFlagsByInstance(String capture) {
  final Map<String, InstanceFlags> result = <String, InstanceFlags>{};
  for (final String line in capture.split('\n')) {
    final InstanceFlags? flags = metricsTsvFlags(line);
    if (flags == null) {
      continue;
    }
    final String name = line.split('\t').first;
    if (name.isEmpty) {
      continue;
    }
    result[name] = flags;
  }
  return result;
}

RuntimeState? _runtimeStateFromName(String name) {
  for (final RuntimeState state in RuntimeState.values) {
    if (state.name == name) {
      return state;
    }
  }
  return null;
}

/// The largest epoch offset [DateTime] accepts, in milliseconds.
const int _maxEpochMilliseconds = 8640000000000000;

int? _jsonToInt(Object? value) =>
    value is num && value.isFinite ? value.toInt() : null;

double? _jsonToDouble(Object? value) => value is num ? value.toDouble() : null;

int? _tsvInt(String cell) => cell == '-' ? null : int.tryParse(cell);

/// `double.tryParse` accepts `NaN` and `Infinity`, which no reading is.
double? _tsvDouble(String cell) {
  final double? value = cell == '-' ? null : double.tryParse(cell);
  return value != null && value.isFinite ? value : null;
}

String? _tsvString(String cell) => cell == '-' ? null : cell;

/// Replaces every tab, carriage return, and newline in [text] with a single
/// space so a value can neither split a column nor break a row.
String _tsvSanitize(String text) => text.replaceAll(RegExp(r'[\t\r\n]'), ' ');

String _tsvNumberCell(num? value) => value == null ? '-' : '$value';

String _tsvDecimalCell(double? value) =>
    value == null ? '-' : value.toStringAsFixed(1);

String _tsvTextCell(String? value) =>
    value == null || value.isEmpty ? '-' : _tsvSanitize(value);
