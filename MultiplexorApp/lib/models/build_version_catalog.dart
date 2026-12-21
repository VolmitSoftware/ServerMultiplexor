import 'build_cache.dart';
import 'server_minecraft_version.dart';

/// Version recorded by a specific installation, independent of cache updates.
typedef InstalledServerSoftware = ({String type, String name, String version});

class BuildVersionCatalog {
  BuildVersionCatalog({
    required this.type,
    required this.supported,
    required this.latest,
    required this.cache,
    this.latestJar,
    this.recentBuilds = const [],
  });

  final String type;
  final List<String> supported;
  final String? latest;
  final List<BuildCacheEntry> cache;

  // The platform's download for [latest]. The game version alone cannot
  // distinguish two Paper builds or two releases of the same mod loader.
  final String? latestJar;
  final List<String> recentBuilds;

  String? get latestBuild => latestJar == null || latest == null
      ? null
      : serverBuildLabel(type, latest!, latestJar!);
  String? get latestLabel =>
      latest == null ? null : [latest, ?latestBuild].join(' ');

  // Resolve each cache filename only once, even as the dashboard repaints.
  late final Map<String, BuildCacheEntry> _cached = _indexCache();

  Map<String, BuildCacheEntry> _indexCache() {
    final entries = <String, BuildCacheEntry>{};
    for (final item in cache) {
      if (item.type != type) continue;
      final mc = inferServerMinecraftVersion(
        serverType: type,
        jarPaths: [item.jarName],
      );
      if (mc == null) continue;
      if (!entries.containsKey(mc) || item.age < entries[mc]!.age) {
        entries[mc] = item;
      }
    }
    return entries;
  }

  BuildCacheEntry? cachedFor(String version) => _cached[version];

  bool get latestCached =>
      latestBuild != null && _cached[latest]?.jarName == latestJar;

  // A publisher can release another build well inside the cache lifetime.
  bool needsNewBuild(String version) =>
      version == latest && latestBuild != null && !latestCached;

  late final String? cachedLabel = _cachedLabel();

  String? _cachedLabel() {
    if (_cached.isEmpty) return null;
    final mc = _cached.containsKey(latest)
        ? latest!
        : _cached.entries
              .reduce((a, b) => a.value.age <= b.value.age ? a : b)
              .key;
    return [mc, ?serverBuildLabel(type, mc, _cached[mc]!.jarName)].join(' ');
  }

  bool get metadataUnavailable => latest == null;

  List<String> get versions {
    final versions = <String>{...supported, ?latest, ..._cached.keys};
    final List<String> sorted = versions.toList();
    sorted.sort((String a, String b) {
      final List<int> left = _versionOrder(a);
      final List<int> right = _versionOrder(b);
      for (int i = 0; i < left.length || i < right.length; i++) {
        final int order = (i < right.length ? right[i] : 0).compareTo(
          i < left.length ? left[i] : 0,
        );
        if (order != 0) return order;
      }
      return b.compareTo(a);
    });
    return sorted;
  }
}

List<int> _versionOrder(String version) {
  final RegExpMatch? match = RegExp(
    r'^(\d+)\.(\d+)(?:\.(\d+))?(?:-(pre|rc|snapshot)-?(\d+))?$',
  ).firstMatch(version);
  if (match == null) return const <int>[];
  return <int>[
    int.parse(match[1]!),
    int.parse(match[2]!),
    int.parse(match[3] ?? '0'),
    switch (match[4]) {
      'snapshot' => 0,
      'pre' => 1,
      'rc' => 2,
      _ => 3,
    },
    int.parse(match[5] ?? '0'),
  ];
}

/// A short build number or loader version from a canonical cache filename.
String? serverBuildLabel(String type, String mc, String fileName) {
  if (!fileName.endsWith('.jar')) return null;
  final stem = fileName.substring(0, fileName.length - 4);
  final prefix = type == 'neoforge' ? 'neoforge-' : '$type-$mc-';
  if (!stem.startsWith(prefix)) return null;
  final suffix = stem.substring(prefix.length);
  if (type == 'fabric') {
    return RegExp(
      r'^loader\.([\w.-]+)-installer\.',
    ).firstMatch(suffix)?.group(1);
  }
  if (type == 'forge' || type == 'neoforge') {
    return RegExp(r'^([\w.-]+)-installer$').firstMatch(suffix)?.group(1);
  }
  return RegExp(r'^\d+$').hasMatch(suffix) ? '#$suffix' : null;
}
