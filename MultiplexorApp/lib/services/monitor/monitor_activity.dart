import 'dart:collection';

import 'monitor_frame_util.dart';

typedef MonitorEvent = ({DateTime time, String text, bool failed});

/// What actions did in this session, newest last.
final class MonitorActivity {
  static const int _limit = 200;
  final Queue<MonitorEvent> _events = Queue<MonitorEvent>();

  bool get isEmpty => _events.isEmpty;

  void add(String message, {bool failed = false, DateTime? time}) {
    final String text = monitorPlainText(message).trim();
    if (text.isEmpty) return;
    _events.add((time: time ?? DateTime.now(), text: text, failed: failed));
    if (_events.length > _limit) _events.removeFirst();
  }

  /// Newest first, as `20:14  Started lobby`.
  List<({String text, bool failed})>
  get lines => <({String text, bool failed})>[
    for (final MonitorEvent event in _events.toList().reversed)
      (
        text:
            '${event.time.hour.toString().padLeft(2, '0')}:'
            '${event.time.minute.toString().padLeft(2, '0')}  ${event.text}',
        failed: event.failed,
      ),
  ];
}
