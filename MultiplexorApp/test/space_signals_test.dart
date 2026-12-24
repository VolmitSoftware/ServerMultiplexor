import 'package:multiplexor/utils/terminal/ansi.dart';
import 'package:multiplexor/utils/terminal/space.dart';
import 'package:multiplexor/utils/terminal/space/signals.dart';
import 'package:multiplexor/utils/terminal/theme.dart';
import 'package:test/test.dart';

final MonitorTheme theme = MonitorTheme.detect(
  env: {'COLORTERM': 'truecolor', 'LANG': 'en_US.UTF-8'},
  isTty: true,
);

NebulaLayer sky(SpaceBackground space) => NebulaLayer(
  List.filled(30, ' ' * 140),
  140,
  theme,
  openTop: 0,
  openBottom: 30,
  space: space,
);

/// Ticks from [from] on for which [queue] has something to draw.
int lasts(SignalQueue queue, int from) {
  int tick = from;
  while (queue.advance(tick)) {
    tick++;
  }
  return tick - from;
}

void main() {
  test('each signal lasts one to two seconds and is then gone', () {
    for (final SpaceSignal signal in SpaceSignal.values) {
      final SignalQueue queue = SignalQueue()..add(signal);
      final int ticks = lasts(queue, 700);
      expect(
        ticks * NebulaLayer.interval.inMilliseconds,
        inInclusiveRange(1000, 2000),
      );
      expect(queue.advance(900), isFalse);
    }
  });

  test('a burst of signals is cut short instead of queued for minutes', () {
    final SignalQueue queue = SignalQueue();
    for (int i = 0; i < 500; i++) {
      queue.add(SpaceSignal.started);
    }
    expect(lasts(queue, 0), lessThanOrEqualTo(40));
  });

  test('signals start one after another', () {
    final SignalQueue queue = SignalQueue()
      ..add(SpaceSignal.started)
      ..add(SpaceSignal.failed);
    expect(queue.advance(10), isTrue);
    bool red(int tick) {
      bool seen = false;
      queue.paint(tick, (width: 200, height: 100), (int x, int y, int color) {
        if (color >> 16 > 2 * (color >> 8 & 255)) seen = true;
      });
      return seen;
    }

    expect(red(12), isFalse);
    expect(red(18), isTrue);
  });

  test('a signal begun on a clock that ran ahead is dropped', () {
    final SignalQueue queue = SignalQueue()..add(SpaceSignal.stopped);
    expect(queue.advance(5000), isTrue);
    expect(queue.advance(3), isFalse);
  });

  test('a signal survives a new layer and leaves the scene as it was', () {
    for (final SpaceScene scene in SpaceScene.values) {
      if (scene == SpaceScene.off) continue;
      for (final SpaceSignal signal in SpaceSignal.values) {
        final SpaceBackground quiet = SpaceBackground()..scene = scene;
        final SpaceBackground eventful = SpaceBackground()..scene = scene;
        final NebulaLayer calm = sky(quiet);
        eventful.signal(signal);
        int seen = 0, most = 0;
        for (int tick = 300; tick < 300 + SignalQueue.ticksOf(signal); tick++) {
          final List<String> marked = sky(eventful).rowsAt(tick);
          final List<String> without = calm.rowsAt(tick);
          expect(marked.map(Ansi.visibleLength).toSet(), {140});
          final int added = _dots(marked) - _dots(without);
          if (marked.join() != without.join()) seen++;
          if (added > most) most = added;
        }
        expect(seen, greaterThan(9), reason: '$scene $signal');
        // An event is a thin streak or a small burst, never a flash.
        expect(most, lessThan(140 * 30 * 8 * 0.03), reason: '$scene $signal');
        expect(sky(eventful).rowsAt(340), sky(quiet).rowsAt(340));
      }
    }
  });
}

int _dots(List<String> rows) {
  int dots = 0;
  for (final int unit in rows.join().codeUnits) {
    if (unit < 0x2800 || unit > 0x28ff) continue;
    for (int bits = unit - 0x2800; bits > 0; bits >>= 1) {
      dots += bits & 1;
    }
  }
  return dots;
}
