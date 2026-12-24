import 'dart:math' as math;

import 'canvas.dart';
import 'model.dart';

/// Receives the dots of a passing event.
typedef SpacePlot = void Function(int x, int y, int color);

typedef _Event = ({SpaceSignal kind, int start, int seed});

/// Events waiting for a frame and the ones under way. Both lists are bounded:
/// starting forty servers at once should not turn into a meteor storm.
final class SignalQueue {
  static const int most = 4;
  static const int _spacing = 5;
  final List<SpaceSignal> _waiting = [];
  final List<_Event> _running = [];
  int _count = 0;

  static int ticksOf(SpaceSignal kind) => switch (kind) {
    SpaceSignal.started => 18,
    SpaceSignal.stopped => 20,
    SpaceSignal.failed => 14,
  };

  void add(SpaceSignal signal) {
    if (_waiting.length == most) _waiting.removeAt(0);
    _waiting.add(signal);
  }

  /// Starts what is waiting and drops what is over. Returns whether anything
  /// is left to draw at [tick].
  bool advance(int tick) {
    // A start far ahead was counted on another dashboard's clock.
    _running.removeWhere(
      (event) =>
          tick >= event.start + ticksOf(event.kind) ||
          event.start > tick + most * _spacing,
    );
    while (_waiting.isNotEmpty && _running.length < most) {
      final int free = _running.isEmpty ? tick : _running.last.start + _spacing;
      _running.add((
        kind: _waiting.removeAt(0),
        start: math.max(tick, free),
        seed: cellHash(_count++, 8191),
      ));
    }
    return _running.isNotEmpty;
  }

  /// Draws every event across an [area] measured in dots.
  void paint(int tick, ({int width, int height}) area, SpacePlot plot) {
    void at(double x, double y, int color) => plot(x.floor(), y.floor(), color);
    for (final _Event event in _running) {
      final int age = tick - event.start;
      if (age < 0) continue;
      final double done = age / ticksOf(event.kind);
      if (event.kind == SpaceSignal.failed) {
        _flare(event.seed, done, area.width, area.height, at);
      } else {
        _comet(event, done, area.width, area.height, at);
      }
    }
  }

  /// Rises across the view for a start; sinks, shorter and duller, for a stop.
  void _comet(
    _Event event,
    double done,
    int width,
    int height,
    void Function(double x, double y, int color) at,
  ) {
    final bool rising = event.kind == SpaceSignal.started;
    final bool mirrored = event.seed.isOdd;
    final double shift = ((event.seed >> 4 & 255) / 255 - 0.5) * 0.2;
    final double tail = rising ? 0.34 : 0.2;
    final int steps = (width * tail * 1.2).ceil();
    final int warm = rising ? 0x6fe6b4 : 0xc9a06a;
    final int cold = rising ? 0x2f7fb0 : 0x5a5f78;
    final double fade = rising
        ? math.min(1, (1 - done) * 5)
        : 0.6 * math.min(1, (1 - done) * 2.5);
    for (int i = steps; i >= 0; i--) {
      final double back = i / steps;
      final double p = done * (1 + tail) - back * tail;
      if (p < 0 || p > 1) continue;
      final double across = rising ? p : 0.72 - 0.42 * p;
      final double x = (mirrored ? 1 - across : across) * width;
      final double y =
          (rising
              ? 0.86 + shift - 0.78 * p + 0.22 * p * p
              : 0.06 + 0.9 * p * p + 0.1 * p) *
          height;
      final double level = math.pow(1 - back, 1.5) * fade;
      at(x, y, dimmed(blend(warm, cold, back * 1.4), level));
      if (back < 0.22) at(x, y + 1, dimmed(warm, level * 0.8));
      // Loose dust drifts off the tail.
      if (i % 4 == 0 && back > 0.1) {
        final double drift = ((cellHash(i, event.seed) & 255) / 255 - 0.5) * 9;
        at(x, y + drift * back, dimmed(cold, level * 0.8));
      }
      if (i == 0) {
        final int head = dimmed(0xe4f6ef, fade);
        for (final (double dx, double dy) in const [
          (0, 0),
          (1, 0),
          (0, 1),
          (1, 1),
          (-1, 0),
          (2, 1),
          (0, -1),
          (1, 2),
        ]) {
          at(x + dx, y + dy, head);
        }
      }
    }
  }

  /// A small red burst that opens fast and dies down in place.
  void _flare(
    int seed,
    double done,
    int width,
    int height,
    void Function(double x, double y, int color) at,
  ) {
    final double x = width * (0.24 + 0.52 * (seed & 255) / 255);
    final double y = height * (0.3 + 0.35 * (seed >> 8 & 255) / 255);
    final double reach = math.min(24, height * 0.4) * math.sqrt(done);
    final double level = done < 0.15
        ? done / 0.15
        : math.pow(1 - done, 1.4) * 1.3;
    for (int i = 0; i < 60; i++) {
      final int spark = cellHash(i, seed);
      final double angle = i * 2.399963;
      final double off = reach * math.sqrt((spark & 255) / 255);
      at(
        x + off * math.cos(angle),
        y + off * math.sin(angle),
        dimmed(
          blend(0xffb09a, 0xe0394a, off / 9),
          math.min(1, level) * (0.45 + 0.55 * (spark >> 8 & 255) / 255),
        ),
      );
    }
    for (int i = 0; i < 4; i++) {
      final double length = reach * (i.isEven ? 1.25 : 0.7);
      for (double d = 0; d < length; d++) {
        final int color = dimmed(
          0xff5060,
          math.min(1, level) * (1 - d / length),
        );
        at(
          x +
              (i == 0
                  ? d
                  : i == 2
                  ? -d
                  : 0),
          y +
              (i == 1
                  ? d
                  : i == 3
                  ? -d
                  : 0),
          color,
        );
      }
    }
  }
}
