import 'dart:async';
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
  void open({Future<BuildVersionCatalog> Function(String)? load}) {
    dialog = NewServerDialog(
      platforms: [
        (type: 'paper', label: 'Paper', content: 'Plugins'),
        (type: 'mohist', label: 'Mohist', content: 'Mods + plugins'),
        for (int i = 2; i < 10; i++)
          (type: 'server$i', label: 'Server $i', content: 'Mods'),
      ],
      loadAges: () async => {'paper': const Duration(hours: 1)},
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
        (b) => b.row >= 0 && b.row < h && b.colStart >= 0 && b.colEnd <= w,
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
}
