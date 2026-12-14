import 'dart:async';
import 'dart:math' as math;

import '../../models/build_cache.dart';
import '../../models/build_version_catalog.dart';
import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/panel.dart';
import '../../utils/terminal/modal_surface.dart';
import '../../utils/terminal/term_events.dart';
import '../../utils/terminal/theme.dart';
import 'monitor_hitbox.dart';

typedef ServerPlatform = ({String type, String label, String content});
typedef ServerDraft = ({
  BuildVersionCatalog catalog,
  String version,
  String name,
  bool shared,
  bool plugins,
});

enum NewServerResult { pending, cancel, submit }

/// The dashboard retains terminal ownership until a complete draft is accepted.
class NewServerDialog {
  NewServerDialog({
    required this.platforms,
    required this.loadAges,
    required this.loadVersions,
    required this.validName,
    required this.validVersion,
    required this.create,
    required this.redraw,
    String? initialType,
  }) : _index = math.max(
         0,
         platforms.indexWhere((p) => p.type == initialType),
       ) {
    unawaited(_readAges());
  }

  final List<ServerPlatform> platforms;
  final Future<Map<String, Duration?>> Function() loadAges;
  final Future<BuildVersionCatalog> Function(String) loadVersions;
  final bool Function(String) validName, validVersion;
  final Future<void> Function(ServerDraft) create;
  final void Function() redraw;
  int _index;
  ServerPlatform get _platform => platforms[_index];
  Map<String, Duration?>? _ages;
  bool _ageError = false;
  bool _setup = false;
  bool _shared = true, _plugins = true;
  bool get _hybrid => _platform.type == 'mohist';
  int get _submit => _hybrid ? 4 : 3;
  int _field = 0;
  String _version = '';
  String? _customName;
  String get _name => _customName ?? '${_platform.type}-$_version';
  BuildVersionCatalog? _catalog;
  List<String> _versions = const [];
  int _request = 0;
  String? _error, _pressed;
  bool _replace = true;
  late ServerDraft draft;

  Future<void> _readAges() async {
    try {
      _ages = await loadAges();
    } catch (_) {
      _ageError = true;
    }
    redraw();
  }

  Future<void> _configure() async {
    final request = ++_request;
    _setup = true;
    _field = 0;
    _catalog = null;
    _customName = null;
    _version = '';
    _shared = _plugins = _replace = true;
    _error = null;
    try {
      final catalog = await loadVersions(_platform.type);
      if (_request != request) return;
      _catalog = catalog;
      _versions = catalog.versions;
      _version = catalog.latest ?? _versions.firstOrNull ?? '';
    } catch (_) {
      if (_request != request) return;
      _error = 'Could not load versions. Enter to retry.';
    }
    redraw();
  }

  void _focus(int index) {
    _field = index;
    _replace = true;
    _error = null;
  }

  void _cycle(int delta) {
    if (_versions.isEmpty) return;
    final current = _versions.indexOf(_version);
    _version =
        _versions[current < 0 ? 0 : (current + delta) % _versions.length];
    _replace = true;
    _error = null;
  }

  NewServerResult handle(TermEvent event, List<MonitorHitbox> hits) {
    const pending = NewServerResult.pending;
    final key = event.kind;
    if (key == TermEventKind.ctrlC) return NewServerResult.cancel;
    if (key == TermEventKind.escape) {
      if (!_setup) return NewServerResult.cancel;
      _request++;
      _setup = false;
      _pressed = null;
      return pending;
    }
    if (hits.isEmpty) return pending;
    String? clicked;
    if (key == TermEventKind.mouseDown || key == TermEventKind.mouseUp) {
      if (event.button != 0) return pending;
      final id = hitTest(hits, row: event.row - 1, col: event.col - 1);
      if (key == TermEventKind.mouseDown) {
        _pressed = id;
        return pending;
      }
      clicked = _pressed;
      _pressed = null;
      if (clicked == null || clicked != id) return pending;
      if (clicked == 'dismiss') return NewServerResult.cancel;
    }
    final delta = switch (key) {
      TermEventKind.arrowUp || TermEventKind.wheelUp => -1,
      TermEventKind.arrowDown ||
      TermEventKind.wheelDown ||
      TermEventKind.tab => 1,
      _ => 0,
    };
    if (!_setup) {
      if (clicked != null) _index = int.parse(clicked);
      if (key == TermEventKind.home) _index = 0;
      if (key == TermEventKind.end) _index = platforms.length - 1;
      _index = (_index + delta).clamp(0, platforms.length - 1);
      if (clicked != null || key == TermEventKind.enter) {
        unawaited(_configure());
      }
      return pending;
    }
    final catalog = _catalog;
    if (catalog == null) {
      if (_error != null && key == TermEventKind.enter) unawaited(_configure());
      return pending;
    }
    if (clicked == 'prev' || clicked == 'next') {
      _focus(0);
      _cycle(clicked == 'prev' ? -1 : 1);
      return pending;
    }
    if (clicked != null) {
      _focus(int.parse(clicked));
      if (_field < 2) return pending;
    }
    if (delta != 0) {
      _focus((_field + delta) % (_submit + 1));
      return pending;
    }
    if (_field == 0 &&
        (key == TermEventKind.arrowLeft || key == TermEventKind.arrowRight)) {
      _cycle(key == TermEventKind.arrowLeft ? -1 : 1);
      return pending;
    }
    if (_field < 2 &&
        (key == TermEventKind.char ||
            key == TermEventKind.backspace ||
            key == TermEventKind.delete)) {
      final text = _field == 0 ? _version : _name;
      final String updated;
      if (key == TermEventKind.char) {
        if (!RegExp(r'^[a-zA-Z0-9._-]+$').hasMatch(event.char)) return pending;
        updated = (_replace ? '' : text) + event.char;
      } else {
        updated = text.isEmpty || key == TermEventKind.delete
            ? ''
            : text.substring(0, text.length - 1);
      }
      if (_field == 0) {
        _version = updated;
      } else {
        _customName = updated;
      }
      _replace = false;
      _error = null;
      return pending;
    }
    if (clicked == null &&
        key != TermEventKind.enter &&
        !(key == TermEventKind.char &&
            event.char == ' ' &&
            _field >= 2 &&
            _field < _submit)) {
      return pending;
    }
    if (_field < 2) {
      _focus(_field + 1);
    } else if (_field < _submit) {
      if (_field == 2) {
        _shared = !_shared;
      } else {
        _plugins = !_plugins;
      }
    } else if (!validVersion(_version) && !_versions.contains(_version)) {
      _focus(0);
      _error = 'Enter a version like 1.21.11 or 26.1.2.';
    } else if (!validName(_name)) {
      _focus(1);
      _error = 'Use letters, numbers, dots, _ or - in the name.';
    } else {
      draft = (
        catalog: catalog,
        version: _version,
        name: _name,
        shared: _shared,
        plugins: _hybrid && _plugins,
      );
      return NewServerResult.submit;
    }
    return pending;
  }

  MonitorFrame render(
    MonitorFrame base,
    int columns,
    int lines,
    MonitorTheme theme,
  ) {
    final glyphs = theme.glyphs;
    final width = math.min(columns - 2, 64);
    final inner = width - 4;
    final x = (columns - width) ~/ 2;
    final hits = <MonitorHitbox>[];
    final content = <String>[];
    final strong = theme.bold + theme.textStrong;
    String paint(String s, String tone) => theme.paint(s, tone);
    String fit(String s, int size) =>
        Ansi.padVisible(Ansi.ellipsize(s, size, glyphs.ellipsis), size);
    if (columns < 38 || lines < 10) {
      return MonitorFrame(
        rows: modalSurface(
          base: base.rows,
          card: [fit('New server needs 38x10. Esc back', columns)],
          columns: columns,
          lines: lines,
          theme: theme,
        ),
        hitboxes: const [],
      );
    }
    void add(String text, {String? id, String? bg}) {
      if (id != null) {
        hits.add(
          MonitorHitbox(
            id: id,
            row: content.length + 1,
            colStart: 2,
            colEnd: width - 2,
            kind: MonitorHitKind.button,
          ),
        );
      }
      content.add(theme.surface(fit(text, inner), bg ?? theme.panel));
    }

    final roomy = lines >= 20;
    if (!_setup) {
      final stride = ((lines - 10) ~/ platforms.length).clamp(1, 3);
      final count = math.min(platforms.length, (lines - 6) ~/ stride);
      final start = (_index - count + 1).clamp(0, _index);
      final showContent = inner >= 46;
      if (roomy) add('');
      final nameWidth = inner >= 46 ? 16 : 13;
      add(
        '${fit('   Platform', nameWidth)}${showContent ? 'Content'.padRight(18) : ''}Build cache',
        bg: theme.panel,
      );
      for (int i = start; i < start + count; i++) {
        final p = platforms[i];
        final selected = _index == i;
        final age = _ages?[p.type];
        final detail = _ageError
            ? 'Unavailable'
            : _ages == null
            ? 'Checking...'
            : age == null
            ? 'Not cached'
            : formatBuildAge(age);
        final tone = age == null
            ? theme.faint
            : age <= BuildCachePolicy.ttl
            ? theme.ok
            : theme.warn;
        final label =
            paint(selected ? ' ${glyphs.selector} ' : '   ', theme.accent) +
            paint(
              p.label.padRight(nameWidth - 3),
              selected ? strong : theme.text,
            ) +
            (showContent ? paint(p.content.padRight(18), theme.muted) : '') +
            paint(detail, tone);
        for (int k = 0; k < stride; k++) {
          add(
            k == stride ~/ 2 ? label : '',
            id: '$i',
            bg: selected
                ? theme.selectionBar
                : i.isEven
                ? theme.alternateRow
                : theme.panel,
          );
        }
      }
      if (roomy) add('');
      add(paint('Enter  Select     Esc  Back', theme.muted));
    } else if (_catalog == null) {
      add('');
      add(
        paint(
          _error ?? 'Loading Minecraft versions...',
          _error == null ? theme.muted : theme.warn,
        ),
      );
      add('');
      add(paint('Esc back', theme.muted));
    } else {
      final catalog = _catalog!;
      final age = newestCachedAge(catalog.cache, version: _version);
      final info = [
        if (_version == catalog.latest) 'Latest',
        if (catalog.metadataUnavailable) 'Offline',
        if (age != null) 'Cached ${formatBuildAge(age)}',
      ].join('   ');
      if (roomy) add('');
      void field(int n, String label) {
        final focused = _field == n;
        final text =
            paint(focused ? ' ${glyphs.selector} ' : '   ', theme.accent) +
            paint(label, focused ? strong : theme.text);
        final bg = focused
            ? theme.selectionBar
            : n == _submit
            ? theme.alternateRow
            : n.isEven
            ? theme.alternateRow
            : theme.panel;
        if (roomy && n == _submit) add('', id: '$n', bg: bg);
        add(text, id: '$n', bg: bg);
        if (roomy && n == _submit) add('', id: '$n', bg: bg);
      }

      String value(String s, int n) {
        final max = inner - (n == 0 ? 24 : 16);
        final caret = _field == n && !_replace ? '_' : '';
        final text = s + caret;
        return text.length <= max
            ? text
            : glyphs.ellipsis + text.substring(text.length - max + 1);
      }

      final version = value(_version, 0);
      final cycling = _versions.length > 1;
      field(0, 'Minecraft   ${cycling ? '<  $version  >' : version}');
      if (cycling) {
        for (final (id, col) in [('prev', 17), ('next', 22 + version.length)]) {
          hits.add(
            MonitorHitbox(
              id: id,
              row: content.length,
              colStart: col - 1,
              colEnd: col + 2,
              kind: MonitorHitKind.button,
            ),
          );
        }
      }
      if (lines >= 13) {
        add(
          paint(inner >= 46 ? '               $info' : '   $info', theme.muted),
        );
      }
      field(1, 'Name        ${value(_name, 1)}');
      if (roomy) add('');
      field(
        2,
        '[${_shared ? "x" : " "}] ${_hybrid ? "Forge mods" : "Shared drop-ins and ops"}',
      );
      if (_hybrid) field(3, '[${_plugins ? "x" : " "}] Plugin drop-ins');
      if (lines >= 15) add('');
      field(
        _submit,
        !_hybrid && !_shared ? 'Continue to isolated setup' : 'Create server',
      );
      if (lines >= 14) add('');
      final hint = _field == 0
          ? (cycling ? 'Left/right or type a version' : 'Type a version')
          : _field == 1
          ? 'Type a server name'
          : _field == _submit
          ? 'Enter to continue'
          : 'Space toggles sharing';
      add(
        paint(
          _error ??
              (inner >= 53
                  ? '$hint    Tab next    Esc back'
                  : '$hint    Esc back'),
          _error == null ? theme.muted : theme.warn,
        ),
      );
    }
    final card = renderPanel(
      title: _setup ? 'New server / ${_platform.label}' : 'New server',
      content: content,
      width: width,
      theme: theme,
      emphasis: PanelEmphasis.active,
    );
    final y = (lines - card.length) ~/ 2;
    final output = modalSurface(
      base: base.rows,
      card: card,
      columns: columns,
      lines: lines,
      theme: theme,
    );
    return MonitorFrame(
      rows: output,
      hitboxes: [
        for (int i = 0; i < lines; i++) ...[
          if (i < y || i >= y + card.length)
            MonitorHitbox(
              id: 'dismiss',
              row: i,
              colStart: 0,
              colEnd: columns,
              kind: MonitorHitKind.modalScrim,
            )
          else ...[
            MonitorHitbox(
              id: 'dismiss',
              row: i,
              colStart: 0,
              colEnd: x,
              kind: MonitorHitKind.modalScrim,
            ),
            MonitorHitbox(
              id: 'dismiss',
              row: i,
              colStart: x + width,
              colEnd: columns,
              kind: MonitorHitKind.modalScrim,
            ),
          ],
        ],
        for (final b in hits)
          MonitorHitbox(
            id: b.id,
            row: y + b.row,
            colStart: x + b.colStart,
            colEnd: x + b.colEnd,
            kind: b.kind,
          ),
      ],
    );
  }
}
