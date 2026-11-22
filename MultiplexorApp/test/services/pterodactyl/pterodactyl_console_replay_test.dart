import 'package:multiplexor/services/pterodactyl/pterodactyl_console_replay.dart';
import 'package:test/test.dart';

void main() {
  List<String> feed(
    PterodactylConsoleReplayFilter filter,
    List<String> lines,
  ) => <String>[
    for (final String line in lines) ...filter.accept(<String>[line]),
  ];

  test('drops replayed lines already shown and keeps the new ones', () {
    final PterodactylConsoleReplayFilter filter =
        PterodactylConsoleReplayFilter();
    expect(feed(filter, <String>['a', 'b', 'c']), <String>['a', 'b', 'c']);

    filter.beginReplay();
    expect(feed(filter, <String>['a', 'b', 'c', 'd', 'e']), <String>['d', 'e']);
    // Live output after the replay is never filtered.
    expect(feed(filter, <String>['c']), <String>['c']);
  });

  test('a replay may start part-way through the shown tail', () {
    final PterodactylConsoleReplayFilter filter =
        PterodactylConsoleReplayFilter();
    feed(filter, <String>['x', 'a', 'b', 'c']);

    filter.beginReplay();
    expect(feed(filter, <String>['b', 'c', 'd']), <String>['d']);
  });

  test('repeated lines align on the longest overlap', () {
    final PterodactylConsoleReplayFilter filter =
        PterodactylConsoleReplayFilter();
    feed(filter, <String>['a', 'b', 'a', 'b']);

    filter.beginReplay();
    expect(feed(filter, <String>['a', 'b', 'a', 'b', 'n']), <String>['n']);
  });

  test('a replay with nothing new shows nothing', () {
    final PterodactylConsoleReplayFilter filter =
        PterodactylConsoleReplayFilter();
    feed(filter, <String>['a', 'b', 'c']);

    filter.beginReplay();
    expect(feed(filter, <String>['a', 'b', 'c']), isEmpty);
    expect(feed(filter, <String>['a']), <String>['a']);
  });

  test('a log that restarted is shown in full', () {
    final PterodactylConsoleReplayFilter filter =
        PterodactylConsoleReplayFilter();
    feed(filter, <String>['boot', 'x1', 'x2']);

    filter.beginReplay();
    expect(feed(filter, <String>['boot', 'y1']), <String>['boot', 'y1']);
  });

  test('flush releases held lines that never proved to be repeats', () {
    final PterodactylConsoleReplayFilter filter =
        PterodactylConsoleReplayFilter();
    feed(filter, <String>['p', 'q', 'r']);

    filter.beginReplay();
    expect(feed(filter, <String>['p', 'q']), isEmpty);
    expect(filter.flush(), <String>['p', 'q']);
    expect(feed(filter, <String>['p']), <String>['p']);
  });

  test('flush drops held lines covered by a completed overlap', () {
    final PterodactylConsoleReplayFilter filter =
        PterodactylConsoleReplayFilter();
    feed(filter, <String>['a', 'b', 'a', 'b']);

    filter.beginReplay();
    expect(feed(filter, <String>['a', 'b']), isEmpty);
    expect(filter.flush(), isEmpty);
  });

  test('only the most recent lines are remembered', () {
    final PterodactylConsoleReplayFilter filter =
        PterodactylConsoleReplayFilter();
    final List<String> shown = <String>[
      for (
        int line = 0;
        line <= PterodactylConsoleReplayFilter.tailCapacity;
        line++
      )
        'line $line',
    ];
    feed(filter, shown);

    // The first line fell out of the tail, so its replay is not a repeat.
    filter.beginReplay();
    expect(feed(filter, <String>[shown.first, 'new']), <String>[
      shown.first,
      'new',
    ]);
  });

  test('nothing shown yet means nothing to filter', () {
    final PterodactylConsoleReplayFilter filter =
        PterodactylConsoleReplayFilter();

    filter.beginReplay();
    expect(filter.accept(<String>['a', 'b']), <String>['a', 'b']);
  });

  test('one event may carry several lines', () {
    final PterodactylConsoleReplayFilter filter =
        PterodactylConsoleReplayFilter();
    filter.accept(<String>['a', 'b']);

    filter.beginReplay();
    expect(filter.accept(<String>['a', 'b', 'c']), <String>['c']);
  });
}
