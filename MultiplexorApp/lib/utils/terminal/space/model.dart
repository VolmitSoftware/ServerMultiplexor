/// The animated backgrounds, in the order the dashboard cycles through them.
enum SpaceScene {
  galaxy('Galaxy'),
  orbit('Orbit'),
  blackHole('Black hole'),
  warp('Warp'),
  off('Off');

  const SpaceScene(this.label);
  final String label;
}

/// Something that happened to a server, shown once as a passing event.
enum SpaceSignal { started, stopped, failed }

/// One server as the orbit scene draws it.
final class SpaceBody {
  const SpaceBody({
    required this.name,
    required this.tone,
    required this.live,
    this.focused = false,
    this.pending = false,
    this.load = 0,
    this.size = 0,
  });

  final String name;

  /// Foreground escape of the server's platform.
  final String tone;
  final bool live, focused, pending;

  /// Share of CPU and of memory in use, both 0 to 1.
  final double load, size;
}
