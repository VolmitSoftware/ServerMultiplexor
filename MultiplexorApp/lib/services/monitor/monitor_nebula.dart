import '../../utils/terminal/nebula.dart';
import 'monitor_hitbox.dart';

/// The static content and hitboxes are reused between telemetry updates.
final class NebulaFrame extends MonitorFrame {
  NebulaFrame(this.layer, {required super.hitboxes, required int tick})
    : super(rows: layer.rowsAt(tick));

  final NebulaLayer layer;
  static const interval = NebulaLayer.interval;
  String textAt(int tick) => layer.rowsAt(tick).join('\n');
}
