import '../runtime_state.dart';
import 'metric_sample.dart';
import 'monitor_frame_util.dart';

enum MonitorSort {
  platform('platform', 'Type'),
  name('name', ''),
  state('state', 'State'),
  players('players', 'Players'),
  cpu('cpu', 'CPU'),
  memory('memory', 'Memory');

  const MonitorSort(this.label, this.column);

  final String label;

  /// The table heading it belongs to; empty for the server name.
  final String column;

  static MonitorSort? named(String name) {
    for (final MonitorSort sort in values) {
      if (sort.label == name.toLowerCase()) return sort;
    }
    return null;
  }

  static MonitorSort? forColumn(String column) {
    for (final MonitorSort sort in values) {
      if (sort.column == column) return sort;
    }
    return null;
  }
}

/// The part of the fleet the list shows and its order. [MonitorSort.platform]
/// is the provider's own order.
final class MonitorListView {
  String filter = '';
  MonitorSort sort = MonitorSort.platform;

  /// Turns the sort around: for readings the largest comes first unless set.
  bool reversed = false;

  /// The first row on screen, kept so the list only scrolls when it must.
  int top = 0;

  /// Picks [value], or turns the order around when it is already in force.
  void sortBy(MonitorSort value) {
    if (sort == value) {
      reversed = !reversed;
    } else {
      sort = value;
      reversed = false;
    }
  }

  /// The servers to list. A checked server always stays, so an action on the
  /// checked ones never reaches a row that is out of sight.
  List<String> apply(MonitorSnapshot snapshot, Set<String> checked) {
    final List<String> terms = filter
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((String term) => term.isNotEmpty)
        .toList();
    final List<String> shown = <String>[
      for (final String id in snapshot.instances)
        if (checked.contains(id) || _matches(snapshot, id, terms)) id,
    ];
    if (snapshot.machines.isEmpty) return _ordered(snapshot, shown);
    return <String>[
      for (final MonitorMachine machine in snapshot.machines)
        ..._ordered(snapshot, <String>[
          for (final String id in shown)
            if (snapshot.machineFor(id) == machine) id,
        ]),
    ];
  }

  /// The servers of one machine in the chosen order.
  List<String> _ordered(MonitorSnapshot snapshot, List<String> shown) {
    if (sort == MonitorSort.platform) {
      return reversed ? shown.reversed.toList() : shown;
    }
    final Map<String, int> position = <String, int>{
      for (final (int index, String id) in shown.indexed) id: index,
    };
    int compare(String left, String right) {
      final int order = switch (sort) {
        MonitorSort.name =>
          snapshot
              .nameFor(left)
              .toLowerCase()
              .compareTo(snapshot.nameFor(right).toLowerCase()),
        MonitorSort.state => _stateRank(
          snapshot.latestFor(left)?.state,
        ).compareTo(_stateRank(snapshot.latestFor(right)?.state)),
        _ => _reading(
          snapshot.latestFor(right),
        ).compareTo(_reading(snapshot.latestFor(left))),
      };
      return order == 0
          ? position[left]!.compareTo(position[right]!)
          : reversed
          ? -order
          : order;
    }

    return shown..sort(compare);
  }

  num _reading(MetricSample? sample) {
    if (sample == null || sample.state == RuntimeState.stopped) return -1;
    return switch (sort) {
          MonitorSort.players => sample.players,
          MonitorSort.cpu => sample.cpuPercent,
          MonitorSort.memory => sample.rssBytes,
          _ => null,
        } ??
        -1;
  }

  static int _stateRank(RuntimeState? state) => switch (state) {
    RuntimeState.running => 0,
    null => 2,
    RuntimeState.stopped => 3,
    _ => 1,
  };

  static bool _matches(
    MonitorSnapshot snapshot,
    String id,
    List<String> terms,
  ) {
    if (terms.isEmpty) return true;
    final MetricSample? sample = snapshot.latestFor(id);
    final String text = <String>[
      snapshot.nameFor(id),
      ?snapshot.machineFor(id)?.name,
      if (snapshot.view == MonitorView.local)
        snapshot.consumerFor(id).shortName,
      if (sample != null) sample.state.name,
      if (sample?.version != null) sample!.version!,
      if (sample?.port != null) '${sample!.port}',
    ].join(' ').toLowerCase();
    return terms.every(text.contains);
  }
}
