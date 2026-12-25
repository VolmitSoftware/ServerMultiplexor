import 'dart:async';
import 'package:multiplexor/models/build_cache.dart';
import 'package:multiplexor/models/build_version_catalog.dart';
import 'package:multiplexor/services/monitor/monitor_hitbox.dart';
import 'package:multiplexor/services/monitor/new_server_dialog.dart';
import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/term_events.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

final ice = MonitorTheme.detect(
  env: {'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);
BuildVersionCatalog versions(String type) => BuildVersionCatalog(
  type: type,
  supported: const ['26.2', '26.3'],
  latest: '26.3',
  cache: const [],
);

void main() {
  late NewServerDialog dialog;
  late MonitorFrame frame;
  ServerDraft? submitted;
  void open({
    Future<BuildVersionCatalog> Function(String)? load,
    ServerDownloads? downloads,
    Future<InstalledServerSoftware?> Function(String)? installedVersion,
  }) {
    dialog = NewServerDialog(
      platforms: [
        (type: 'paper', label: 'Paper', content: 'Plugins'),
        (type: 'mohist', label: 'Mohist', content: 'Mods + plugins'),
        for (int i = 2; i < 10; i++)
          (type: 'server$i', label: 'Server $i', content: 'Mods'),
      ],
      loadAges: () async => {'paper': const Duration(hours: 1)},
      downloads: downloads,
      installedVersion: installedVersion,
      loadVersions: load ?? (type) async => versions(type),
      create: (draft) async => submitted = draft,
      validName: (s) => s.isNotEmpty && !s.endsWith('.'),
      validVersion: (s) => s.contains('.'),
      redraw: () {},
    );
    submitted = null;
  }

  void draw([int w = 120, int h = 36, MonitorTheme? theme]) {
    frame = dialog.render(
      MonitorFrame(
        rows: List.filled(h, '東京' * w),
        hitboxes: const [
          MonitorHitbox(
            id: 'behind',
            row: 0,
            colStart: 0,
            colEnd: 1,
            kind: MonitorHitKind.button,
          ),
        ],
      ),
      w,
      h,
      theme ?? ice,
    );
    expect(frame.rows, hasLength(h));
    expect(frame.rows.map(Ansi.visibleLength).toSet(), {w});
    expect(
      frame.hitboxes.every(
        (b) =>
            b.top >= 0 &&
            b.top + b.height <= h &&
            b.colStart >= 0 &&
            b.colEnd <= w,
      ),
      isTrue,
    );
    expect(frame.hitboxes.map((b) => b.id), isNot(contains('behind')));
  }

  NewServerResult key(TermEventKind kind, [String char = '']) =>
      dialog.handle(TermEvent(kind, char: char), frame.hitboxes);
  NewServerResult click(String id) {
    final b = frame.hitboxes.firstWhere((b) => b.id == id);
    TermEvent mouse(TermEventKind k) =>
        TermEvent(k, row: b.row + 1, col: b.colStart + 1);
    dialog.handle(mouse(TermEventKind.mouseDown), frame.hitboxes);
    return dialog.handle(mouse(TermEventKind.mouseUp), frame.hitboxes);
  }

  setUp(() {
    open();
    draw();
  });
  test('picker dims the dashboard and intercepts background clicks', () {
    expect(frame.rows.first, contains(Ansi.fgRgb(63, 78, 90)));
    expect(Ansi.strip(frame.rows.join()), contains('東京'));
    expect(click('dismiss'), NewServerResult.cancel);
    expect(submitted, isNull);
  });
  test(
    'layout clips wide glyphs, scrolls, and keeps both stages on resize',
    () async {
      key(TermEventKind.end);
      for (final (w, h) in [
        (38, 10),
        (41, 12),
        (56, 18),
        (65, 19),
        (80, 24),
        (99, 35),
        (120, 48),
      ]) {
        draw(w, h, MonitorTheme.plain());
        expect(frame.rows.join(), contains('Server 9'));
        expect(frame.rows.join(), isNot(contains('\x1b')));
        key(TermEventKind.enter);
        await Future<void>.delayed(Duration.zero);
        draw(w, h);
        expect(Ansi.strip(frame.rows.join()), contains('Create server'));
        key(TermEventKind.escape);
      }
      expect(key(TermEventKind.escape), NewServerResult.cancel);
    },
  );
  test(
    'mouse selection and arrow keys update the version and suggested name',
    () async {
      click('0');
      await Future<void>.delayed(Duration.zero);
      draw();
      click('next');
      draw(56, 18);
      expect(Ansi.strip(frame.rows.join()), contains('paper-26.2'));
      key(TermEventKind.arrowLeft);
      draw();
      expect(Ansi.strip(frame.rows.join()), contains('paper-26.3'));
      click('1');
      key(TermEventKind.char, 'demo');
      click('2');
      draw();
      expect(Ansi.strip(frame.rows.join()), contains('isolated setup'));
      expect(click('3'), NewServerResult.submit);
      expect(submitted, isNull);
      await dialog.create(dialog.draft);
      expect(submitted!.name, 'demo');
      expect(submitted!.shared, isFalse);
      expect(submitted!.plugins, isFalse);
      expect(submitted!.catalog.type, 'paper');
    },
  );
  test(
    'manual version and separate Mohist subscriptions survive validation',
    () async {
      click('1');
      await Future<void>.delayed(Duration.zero);
      draw();
      key(TermEventKind.char, '26.1.2');
      key(TermEventKind.tab);
      key(TermEventKind.delete);
      expect(click('4'), NewServerResult.pending);
      draw();
      expect(Ansi.strip(frame.rows.join()), contains('letters'));
      key(TermEventKind.char, 'hybrid');
      click('2');
      expect(click('4'), NewServerResult.submit);
      expect(dialog.draft.shared, isFalse);
      expect(dialog.draft.plugins, isTrue);
      expect(dialog.draft.version, '26.1.2');
    },
  );
  test(
    'late results for a cancelled platform cannot replace the current form',
    () async {
      final first = Completer<BuildVersionCatalog>();
      open(
        load: (type) =>
            type == 'paper' ? first.future : Future.value(versions(type)),
      );
      draw();
      click('0');
      draw();
      key(TermEventKind.escape);
      draw();
      click('1');
      first.complete(versions('paper'));
      await Future<void>.delayed(Duration.zero);
      draw();
      expect(click('4'), NewServerResult.submit);
      expect(dialog.draft.catalog.type, 'mohist');
      expect(submitted, isNull);
    },
  );

  String text() => Ansi.strip(frame.rows.join('\n'));
  Future<void> flush() => Future<void>.delayed(Duration.zero);
  BuildVersionCatalog paper({int build = 31, int cached = 26}) =>
      BuildVersionCatalog(
        type: 'paper',
        supported: const ['1.21.11', '26.2', '26.3'],
        latest: '26.3',
        latestJar: 'paper-26.3-$build.jar',
        recentBuilds: ['#$build', '#30', '#29'],
        cache: [
          BuildCacheEntry(
            type: 'paper',
            jarName: 'paper-26.3-$cached.jar',
            age: Duration.zero,
          ),
        ],
      );

  test(
    'opens on the selected platform and distinguishes the installed build from cache',
    () async {
      open(
        installedVersion: (id) async {
          expect(id, 'forge/demo');
          return (type: 'mohist', name: 'demo', version: '1.20.2 #170');
        },
        load: (type) async => type != 'mohist'
            ? versions(type)
            : BuildVersionCatalog(
                type: type,
                supported: const ['1.20.2'],
                latest: '1.20.2',
                latestJar: 'mohist-1.20.2-174.jar',
                recentBuilds: const ['#174', '#173'],
                cache: const [
                  BuildCacheEntry(
                    type: 'mohist',
                    jarName: 'mohist-1.20.2-174.jar',
                    age: Duration.zero,
                  ),
                ],
              ),
      );
      dialog.showSoftware('forge/demo');
      await flush();
      for (final (w, h) in [(48, 16), (56, 18), (80, 24), (120, 36)]) {
        draw(w, h);
        expect(text(), contains('Mohist 1.20.2 #170'));
        expect(text(), contains('Up to date'));
        expect(text(), contains('#174  #173'));
      }
    },
  );

  test(
    'a late answer about the server leaves the picked platform alone',
    () async {
      final Completer<InstalledServerSoftware?> answer =
          Completer<InstalledServerSoftware?>();
      open(installedVersion: (_) => answer.future);
      dialog.showSoftware('forge/demo');
      await flush();
      draw();
      key(TermEventKind.arrowDown);
      key(TermEventKind.arrowDown);
      expect(dialog.type, 'server2');
      answer.complete((type: 'mohist', name: 'demo', version: '1.20.2 #170'));
      await flush();
      expect(dialog.type, 'server2');
    },
  );

  test(
    'Versions streams comparisons and refreshes without creating or downloading',
    () async {
      final slow = Completer<BuildVersionCatalog>();
      var calls = 0;
      var downloads = 0;
      open(
        load: (type) async {
          calls++;
          if (type == 'mohist') return slow.future;
          if (type == 'server2') throw StateError('unavailable');
          return type == 'paper'
              ? paper(build: calls == 1 ? 31 : 32)
              : versions(type);
        },
        downloads: ServerDownloads((type, version) async {
          downloads++;
          return true;
        }),
      );
      dialog.showSoftware();
      await flush();
      draw();
      expect(calls, 10);
      expect(text(), contains('Server software'));
      expect(text(), contains('26.3 #26'));
      expect(text(), contains('26.3 #31'));
      expect(text(), contains('#31  #30  #29'));
      expect(text(), contains('26.3  26.2  1.21.11'));
      expect(text(), contains('Checking'));
      expect(text(), contains('Offline'));
      click('1');
      draw();
      key(TermEventKind.enter);
      key(TermEventKind.char, 'r');
      key(TermEventKind.char, 'd');
      await flush();
      expect(calls, 10);
      slow.complete(versions('mohist'));
      await flush();
      draw();
      click('0');
      draw();
      click('refresh');
      key(TermEventKind.char, 'r');
      await flush();
      draw();
      expect(calls, 20);
      expect(text(), contains('26.3 #32'));
      expect(downloads, 0);
      expect(submitted, isNull);
      expect(key(TermEventKind.escape), NewServerResult.cancel);
    },
  );

  test(
    'buttons keep their own mouse targets at short and wide sizes',
    () async {
      open(
        load: (type) async => type == 'paper' ? paper() : versions(type),
        downloads: ServerDownloads((_, _) async => false),
      );
      dialog.showSoftware();
      await flush();
      for (final (w, h) in [
        (38, 10),
        (41, 12),
        (56, 18),
        (65, 19),
        (80, 24),
        (120, 36),
      ]) {
        draw(w, h, MonitorTheme.plainAscii());
        for (final (id, label) in [
          ('refresh', 'Refresh'),
          ('download', 'Download'),
          ('back', 'Back'),
        ]) {
          final hit = frame.hitboxes.singleWhere((b) => b.id == id);
          final offset = frame.rows[hit.row].indexOf(label);
          expect(offset, greaterThanOrEqualTo(0), reason: '$w x $h\n${text()}');
          final col = Ansi.visibleLength(
            frame.rows[hit.row].substring(0, offset),
          );
          for (final row in [hit.top, hit.top + hit.height - 1]) {
            expect(hitTest(frame.hitboxes, row: row, col: col), id);
            expect(
              hitTest(frame.hitboxes, row: row, col: col + label.length - 1),
              id,
            );
          }
        }
        key(TermEventKind.end);
        draw(w, h);
        expect(text(), contains('Server 9'));
        key(TermEventKind.home);
      }
    },
  );

  test(
    'Download is explicit and bound to one platform, even if the card is reopened',
    () async {
      final pending = Completer<bool>();
      final received = <(String, String)>[];
      final jobs = ServerDownloads((type, version) {
        received.add((type, version));
        return pending.future;
      });
      Future<BuildVersionCatalog> load(String type) async => type == 'paper'
          ? paper(cached: pending.isCompleted ? 31 : 26)
          : versions(type);
      open(load: load, downloads: jobs);
      dialog.showSoftware();
      await flush();
      draw();
      click('download');
      key(TermEventKind.char, 'd');
      await flush();
      draw();
      expect(text(), contains('Fetching'));
      expect(jobs.busy, isTrue);
      expect(key(TermEventKind.escape), NewServerResult.cancel);
      open(load: load, downloads: jobs);
      dialog.showSoftware();
      await flush();
      draw();
      key(TermEventKind.char, 'd');
      expect(received, [('paper', '26.3')]);
      pending.complete(true);
      await jobs.settle();
      await flush();
      draw();
      expect(text(), contains('Up to date'));
      expect(frame.hitboxes.map((b) => b.id), isNot(contains('download')));
      key(TermEventKind.char, 'd');
      await flush();
      expect(received, hasLength(1));
      expect(jobs.busy, isFalse);
    },
  );

  test(
    'offline entries retain their cached version and cannot download',
    () async {
      open(
        load: (type) async => BuildVersionCatalog(
          type: type,
          supported: const [],
          latest: null,
          cache: paper().cache,
        ),
        downloads: ServerDownloads((_, _) async => true),
      );
      dialog.showSoftware();
      await flush();
      draw();
      expect(text(), contains('26.3 #26'));
      expect(text(), contains('Offline'));
      expect(frame.hitboxes.map((b) => b.id), isNot(contains('download')));
    },
  );

  test(
    'a failed cache download offers a retry and leaves the row selectable',
    () async {
      var calls = 0;
      open(
        load: (type) async => type == 'paper' ? paper() : versions(type),
        downloads: ServerDownloads((_, _) async {
          calls++;
          throw StateError('offline');
        }),
      );
      dialog.showSoftware();
      await flush();
      draw();
      key(TermEventKind.char, 'd');
      await flush();
      draw();
      expect(text(), contains('d Retry'));
      click('download');
      await flush();
      expect(calls, 2);
      expect(submitted, isNull);
    },
  );

  test(
    'refresh from the picker and form keeps typed values and options',
    () async {
      var calls = 0;
      open(
        load: (type) async {
          if (type != 'paper') return versions(type);
          calls++;
          return paper(build: 30 + calls);
        },
      );
      draw();
      click('refresh');
      await flush();
      draw();
      expect(text(), contains('26.3 #31'));
      click('0');
      await flush();
      draw();
      expect(calls, 1);
      key(TermEventKind.char, '26.2');
      click('1');
      key(TermEventKind.char, 'r');
      key(TermEventKind.char, 'iver');
      click('2');
      draw();
      click('refresh');
      await flush();
      draw();
      expect(text(), contains('Latest 26.3 #32'));
      expect(click('3'), NewServerResult.submit);
      expect(dialog.draft.name, 'river');
      expect(dialog.draft.version, '26.2');
      expect(dialog.draft.shared, isFalse);
      expect(dialog.draft.catalog.latestBuild, '#32');
    },
  );

  test(
    'r follows a new release for an untouched form without changing the name',
    () async {
      var calls = 0;
      open(
        load: (type) async => ++calls == 1
            ? versions(type)
            : BuildVersionCatalog(
                type: type,
                supported: const ['26.3', '26.4'],
                latest: '26.4',
                cache: const [],
              ),
      );
      draw();
      click('0');
      await flush();
      draw();
      click('1');
      key(TermEventKind.char, 'custom');
      click('0');
      key(TermEventKind.char, 'r');
      await flush();
      draw();
      expect(click('3'), NewServerResult.submit);
      expect(dialog.draft.name, 'custom');
      expect(dialog.draft.version, '26.4');
    },
  );

  group('the form', () {
    Future<void> configure() async {
      click('0');
      await flush();
      draw();
    }

    TermEvent over(String id) {
      final MonitorHitbox box = frame.hitboxes.firstWhere(
        (MonitorHitbox box) => box.id == id,
      );
      return TermEvent(
        TermEventKind.mouseMove,
        row: box.row + 1,
        col: box.colStart + 1,
        button: 3,
      );
    }

    test('the version opens every version in a dropdown', () async {
      open(load: (String type) async => paper());
      draw();
      await configure();
      click('version');
      draw();
      expect(text(), contains('1.21.11'));
      key(TermEventKind.end);
      key(TermEventKind.enter);
      draw();
      expect(text(), contains('paper-1.21.11'));
      key(TermEventKind.char, ' ');
      draw();
      key(TermEventKind.escape);
      draw();
      expect(text(), contains('Create server'));
      expect(text(), contains('paper-1.21.11'));
    });

    test('Shift+Tab walks back and the Back chip leaves the form', () async {
      await configure();
      dialog.handle(
        const TermEvent(TermEventKind.tab, shift: true),
        frame.hitboxes,
      );
      expect(key(TermEventKind.enter), NewServerResult.submit);
      expect(click('back'), NewServerResult.pending);
      draw();
      expect(text(), contains('Platform'));
      expect(click('back'), NewServerResult.cancel);
    });

    test('the pointer lights a control without moving the focus', () async {
      await configure();
      final (String?, String?) before = dialog.pointed;
      final List<String> rows = frame.rows;
      dialog.handle(over('1'), frame.hitboxes);
      expect(dialog.pointed, isNot(before));
      draw();
      expect(frame.rows, isNot(rows));
      key(TermEventKind.char, '9');
      draw();
      expect(text(), contains('Name        paper-9'));
    });

    test('a frame carries labels and values, no instructions', () async {
      await configure();
      for (final String hint in <String>['Type a', 'Space ', 'Tab next']) {
        expect(text(), isNot(contains(hint)));
      }
    });
  });
}
