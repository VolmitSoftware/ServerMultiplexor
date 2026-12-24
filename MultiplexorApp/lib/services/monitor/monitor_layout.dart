import 'dart:convert';
import 'dart:io';

import '../../utils/terminal/space.dart';
import 'monitor_activity.dart';
import 'monitor_frame_util.dart';
import 'monitor_keymap.dart';
import 'monitor_list_view.dart';

/// The owner's arrangement of the dashboard. It outlives resizes and
/// Local/Remote switches, and with a [file] also the session. The list filter
/// is not kept: a fresh dashboard shows every server.
final class MonitorLayout {
  MonitorLayout({this.file}) {
    _load();
  }

  final File? file;
  final SpaceBackground space = SpaceBackground();
  final Map<MonitorView, MonitorListView> _lists =
      <MonitorView, MonitorListView>{
        for (final MonitorView view in MonitorView.values)
          view: MonitorListView(),
      };
  final MonitorActivity activity = MonitorActivity();

  /// Commands sent to servers, oldest first.
  final List<String> history = <String>[];
  bool listHidden = false;
  bool wrap = true;
  Duration range = monitorRanges.first;
  String _saved = '';

  MonitorListView list(MonitorView view) => _lists[view]!;

  void toggleList() => listHidden = !listHidden;

  void _load() {
    final File? file = this.file;
    if (file == null) return;
    try {
      final String text = file.readAsStringSync();
      final Object? decoded = jsonDecode(text);
      if (decoded is! Map<String, Object?>) return;
      listHidden = decoded['list_hidden'] == true;
      wrap = decoded['wrap'] != false;
      final Object? minutes = decoded['range_minutes'];
      range = monitorRanges.firstWhere(
        (Duration range) => range.inMinutes == minutes,
        orElse: () => monitorRanges.first,
      );
      space.scene = SpaceScene.values.firstWhere(
        (SpaceScene scene) => scene.name == decoded['scene'],
        orElse: () => SpaceScene.galaxy,
      );
      space.transparent = decoded['transparent'] == true;
      space.animated = decoded['animated'] != false;
      for (final MonitorView view in MonitorView.values) {
        final Object? order = decoded['sort_${view.name}'];
        if (order is! String) continue;
        final MonitorListView list = _lists[view]!;
        list.reversed = order.startsWith('-');
        list.sort =
            MonitorSort.named(order.replaceFirst('-', '')) ??
            MonitorSort.platform;
      }
      _saved = _encode();
    } on FileSystemException {
      return;
    } on FormatException {
      return;
    }
  }

  String _encode() => jsonEncode(<String, Object?>{
    'list_hidden': listHidden,
    'wrap': wrap,
    'range_minutes': range.inMinutes,
    'scene': space.scene.name,
    'transparent': space.transparent,
    'animated': space.animated,
    for (final MonitorView view in MonitorView.values)
      'sort_${view.name}':
          '${_lists[view]!.reversed ? '-' : ''}${_lists[view]!.sort.label}',
  });

  /// Writes what changed since the last call. A disk that refuses costs only
  /// the arrangement of the next session.
  void save() {
    final File? file = this.file;
    if (file == null) return;
    final String text = _encode();
    if (text == _saved) return;
    _saved = text;
    try {
      file.parent.createSync(recursive: true);
      file.writeAsStringSync('$text\n');
    } on FileSystemException {
      return;
    }
  }
}
