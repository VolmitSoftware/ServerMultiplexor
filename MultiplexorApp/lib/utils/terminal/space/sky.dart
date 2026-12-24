import 'canvas.dart';

/// Star colours from cool to hot, weighted toward white and blue.
const List<int> temperatures = [
  0xffb27a,
  0xffd2a1,
  0xfff0dc,
  0xf2f4ff,
  0xd6e2ff,
  0xb4ccff,
  0xa3c0ff,
];

int starColor(int seed) => temperatures[seed % temperatures.length];

/// Brightness of a star that flares briefly once per cycle, 0 to 1.
double twinkle(int seed, int tick) {
  final int cycle = 90 + (seed & 127);
  final int at = (tick + (seed >> 7 & 1023)) % cycle;
  return at >= 12 ? 0 : (at < 5 ? (at + 1) / 5 : (12 - at) / 7);
}

/// The fixed stars behind a scene: mostly single dim dots, a few that flare.
final class Sky {
  Sky(int width, int height) {
    final int count = width * height ~/ 230;
    for (int i = 0; i < count; i++) {
      final int seed = cellHash(i, 7919);
      final int place = cellHash(i, 104729);
      stars.add((
        x: place % width,
        y: (place >> 14) % height,
        seed: seed,
        level:
            0.16 + 0.34 * ((seed >> 9 & 255) / 255) * ((seed >> 9 & 255) / 255),
      ));
    }
  }

  final List<({int x, int y, int seed, double level})> stars = [];

  void paint(SpaceCanvas canvas, int tick) {
    for (final star in stars) {
      final int color = starColor(star.seed);
      final double flare = star.seed & 3 == 0 ? twinkle(star.seed, tick) : 0;
      canvas.light(
        star.x,
        star.y,
        dimmed(color, star.level + 0.55 * flare),
        flare > 0 ? 215 : SpaceCanvas.softLimit,
      );
      if (flare > 0.5 && star.seed & 12 == 0) {
        final int spike = dimmed(color, 0.4 * flare);
        canvas
          ..light(star.x - 1, star.y, spike)
          ..light(star.x + 1, star.y, spike)
          ..light(star.x, star.y - 1, spike)
          ..light(star.x, star.y + 1, spike);
      }
    }
  }
}
