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

/// Downloads belong to the workspace so closing the card never starts a
/// second build or abandons a running BuildTools process.
class ServerDownloads {
  ServerDownloads(this.fetch);

  final Future<bool> Function(String type, String version) fetch;
  final _active = <String, Future<bool>>{};

  bool get busy => _active.isNotEmpty;
  Future<void> settle() => Future.wait(_active.values);
  Future<bool>? pending(String type) => _active[type];

  Future<bool> start(String type, String version) => _active.putIfAbsent(
    type,
    () => Future(() => fetch(type, version))
        .catchError((Object _) => false)
        .whenComplete(() {
          _active.remove(type);
        }),
  );
}

/// The dashboard retains terminal ownership until a complete draft is accepted.
class NewServerDialog {
  NewServerDialog({
    required this.platforms,
    required this.loadAges,
    required this.loadVersions,
    this.downloads,
    this.installedVersion,
    required this.validName,
    required this.validVersion,
    required this.create,
    required this.redraw,
    String? initialType,
  }) : _index = math.max(
         0,
         platforms.indexWhere((p) => p.type == initialType),
       ) {
    scheduleMicrotask(() {
      if (!_showVersions) unawaited(_readAges());
    });
  }

  final List<ServerPlatform> platforms;
  final Future<Map<String, Duration?>> Function() loadAges;
  final Future<BuildVersionCatalog> Function(String) loadVersions;
  final ServerDownloads? downloads;
  final InstalledServerSoftware? Function(String instance)? installedVersion;
  InstalledServerSoftware? _installed;
  final _catalogs = <String, BuildVersionCatalog>{};
  final _checking = <String, Future<BuildVersionCatalog?>>{};
  final _failedDownloads = <String>{};
  bool _software = false;
  bool _showVersions = false;
  bool _versionEdited = false;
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

  /// Open a read-only comparison. Only the separate download action writes.
  void showSoftware([String? instance]) {
    _software = true;
    if (instance != null) {
      try {
        _installed = installedVersion?.call(instance);
        final index = platforms.indexWhere((p) => p.type == _installed?.type);
        if (index >= 0) {
          _index = index;
        } else {
          _installed = null;
        }
      } catch (_) {
        // The server may have disappeared since the last dashboard sweep.
      }
    }
    _refreshList();
  }

  bool get _refreshing =>
      _checking.keys.any((type) => downloads?.pending(type) == null);
  bool get _canUseShortcut => !_setup || _field > 1 || _field == 0 && _replace;

  void _refreshList() {
    if (_refreshing) return;
    _showVersions = true;
    for (final p in platforms) {
      unawaited(_check(p.type));
    }
  }

  Future<BuildVersionCatalog?> _check(String type) => _checking.putIfAbsent(
    type,
    () => _readVersions(type).whenComplete(() {
      _checking.remove(type);
      redraw();
    }),
  );

  Future<BuildVersionCatalog?> _readVersions(String type) async {
    final task = downloads?.pending(type);
    _failedDownloads.remove(type);
    if (task != null && !await task) _failedDownloads.add(type);
    try {
      return _catalogs[type] = await loadVersions(type);
    } catch (_) {
      _catalogs.remove(type);
      return null;
    }
  }

  bool _canDownload(String type) =>
      _software &&
      downloads != null &&
      !_checking.containsKey(type) &&
      _catalogs[type]?.latest != null &&
      !_catalogs[type]!.latestCached;

  void _download() {
    final type = _platform.type;
    final catalog = _catalogs[type];
    if (!_canDownload(type)) return;
    unawaited(downloads!.start(type, catalog!.latest!));
    unawaited(_check(type));
  }

  Future<void> _configure({bool refresh = false}) async {
    final request = ++_request;
    final type = _platform.type;
    if (!refresh) {
      _setup = true;
      _field = 0;
      _catalog = null;
      _customName = null;
      _version = '';
      _versionEdited = false;
      _shared = _plugins = _replace = true;
    }
    _error = null;
    final catalog = !refresh && _showVersions && !_checking.containsKey(type)
        ? _catalogs[type] ?? await _check(type)
        : await _check(type);
    if (_request != request) return;
    if (catalog == null) {
      _error = 'Could not load versions. Press r to retry.';
    } else {
      _catalog = catalog;
      _versions = catalog.versions;
      if (!_versionEdited &&
          (!refresh || catalog.latest != null || _version.isEmpty)) {
        _version = catalog.latest ?? _versions.firstOrNull ?? '';
      }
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
    _versionEdited = true;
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
    final shortcut = key == TermEventKind.char ? event.char : '';
    if (clicked == 'refresh' || shortcut == 'r' && _canUseShortcut) {
      if (!_setup) {
        _refreshList();
      } else if (!_checking.containsKey(_platform.type)) {
        unawaited(_configure(refresh: true));
      }
      return pending;
    }
    if (!_setup) {
      if (clicked == 'download' || shortcut == 'd') {
        _download();
        return pending;
      }
      if (clicked != null) _index = int.parse(clicked);
      if (key == TermEventKind.home) _index = 0;
      if (key == TermEventKind.end) _index = platforms.length - 1;
      _index = (_index + delta).clamp(0, platforms.length - 1);
      if (!_software && (clicked != null || key == TermEventKind.enter)) {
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
        _versionEdited = true;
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
    } else if (_checking.containsKey(_platform.type)) {
      return pending;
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
    final width = math.min(columns - 2, _showVersions && !_setup ? 76 : 64);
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
          card: [fit('Needs 38x10. Esc back', columns)],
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
    String? badge = _software || inner < (_setup ? 46 : 50) ? 'Esc Back' : null;
    final type = _platform.type;
    final checking = _checking.containsKey(type);
    final loading = _setup ? checking : _refreshing;

    final pad = inner < 48 ? ' ' : '  ';
    final refresh = loading
        ? paint('${pad}Checking...$pad', theme.muted)
        : paint(
            '$pad${_canUseShortcut ? 'r ' : ''}Refresh latest$pad',
            theme.bold + theme.primaryButton,
          );
    // Never split a build number or a patch release in a short row.
    String recent(Iterable<String> values, int available) {
      final result = <String>[];
      for (final value in values.take(6)) {
        if (value.length > available) break;
        result.add(value);
        available -= value.length + 2;
      }
      return result.join('  ');
    }

    void actions(String other, {bool download = false, bool tall = false}) {
      final size = Ansi.visibleLength(refresh);
      final gap = inner - size - Ansi.visibleLength(other);
      final row = content.length + (tall ? 2 : 1);
      void action(String id, int start, int end) => hits.add(
        MonitorHitbox(
          id: id,
          row: row,
          height: tall ? 3 : 1,
          colStart: 2 + start,
          colEnd: 2 + end,
          kind: MonitorHitKind.button,
        ),
      );
      if (!loading) action('refresh', 0, size);
      if (download) action('download', size + gap, inner);
      if (tall) add('');
      add(refresh + ' ' * math.max(1, gap) + other);
      if (tall) add('');
    }

    if (!_setup) {
      final compare = _showVersions;
      final wide = inner >= 64;
      final stride = compare
          ? 1
          : ((lines - 10) ~/ platforms.length).clamp(1, 3);
      final tall = compare && lines >= 23;
      final installed = lines >= 14 ? _installed : null;
      final fullLabels = inner >= 48;
      final showHint = _software && lines >= 18;
      final topPadding = installed != null || roomy;
      // Reserve the frame, headings, details and controls before scrolling.
      final listSpace = lines - 3 - (topPadding ? 1 : 0) - (roomy ? 1 : 0);
      final details = (fullLabels ? 2 : 3) + (showHint ? 1 : 0);
      final available = compare
          ? listSpace - details - (tall ? 3 : 1)
          : lines - 6;
      final count = math.min(platforms.length, available ~/ stride);
      final start = (_index - count + 1).clamp(0, _index);
      if (count < platforms.length) {
        badge = '${start + 1}-${start + count}/${platforms.length}  Esc';
      }
      final nameWidth = compare ? (wide ? 15 : 12) : (inner >= 46 ? 16 : 13);
      final versionWidth = (inner - nameWidth - (wide ? 10 : 0)) ~/ 2;
      String cell(String text, {bool short = false}) {
        if (short && text.contains(' ')) {
          // A long loader version or build ID distinguishes the two columns.
          text = text.split(' ').last;
        }
        return '${fit(text, versionWidth - 1)} ';
      }

      if (installed != null) {
        final label = platforms
            .firstWhere((p) => p.type == installed.type)
            .label;
        final lead = inner < 54 ? 'Installed  ' : '   Installed      ';
        add(
          paint(lead, theme.muted) +
              paint('$label ${installed.version}', strong) +
              paint('   ${installed.name}', theme.muted),
        );
      } else if (roomy) {
        add('');
      }
      final headings = compare
          ? cell('Cached') + cell('Latest') + (wide ? 'Status' : '')
          : '${inner >= 46 ? 'Content'.padRight(18) : ''}Build cache';
      add(paint(fit('   Platform', nameWidth) + headings, theme.muted));
      for (int i = start; i < start + count; i++) {
        final p = platforms[i];
        final selected = _index == i;
        final name =
            paint(selected ? ' ${glyphs.selector} ' : '   ', theme.accent) +
            paint(fit(p.label, nameWidth - 3), selected ? strong : theme.text);
        final String detail;
        if (compare) {
          final cat = _catalogs[p.type];
          final cached = cat?.cachedLabel;
          final busy = _checking.containsKey(p.type);
          final latest = cat?.latestLabel;
          final short =
              (cached?.length ?? 0) >= versionWidth ||
              (latest?.length ?? 0) >= versionWidth;
          final (status, tone) = switch (cat) {
            _ when downloads?.pending(p.type) != null => (
              'Fetching',
              theme.accent,
            ),
            _ when busy => ('Checking', theme.muted),
            _ when _failedDownloads.contains(p.type) => ('Failed', theme.crit),
            null ||
            BuildVersionCatalog(latest: null) => ('Offline', theme.warn),
            BuildVersionCatalog(latestCached: true) => ('Current', theme.ok),
            _ when cached == null => ('Available', theme.muted),
            BuildVersionCatalog(latestBuild: null) => ('Unknown', theme.muted),
            _ => ('New build', theme.accent),
          };
          detail =
              paint(
                cell(cached ?? (busy ? glyphs.dash : 'None'), short: short),
                theme.muted,
              ) +
              paint(
                cell(
                  busy && !wide
                      ? status
                      : latest ?? (wide ? glyphs.dash : 'Offline'),
                  short: short,
                ),
                tone,
              ) +
              (wide ? paint(status, tone) : '');
        } else {
          final age = _ages?[p.type];
          final label = _ageError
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
          detail =
              (inner >= 46 ? paint(p.content.padRight(18), theme.muted) : '') +
              paint(label, tone);
        }
        for (int k = 0; k < stride; k++) {
          add(
            k == stride ~/ 2 ? name + detail : '',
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
      final cat = _catalogs[type];
      if (compare) {
        String dataRow(String label, Iterable<String> values) {
          final indent = inner < 54 ? 0 : 3;
          final head = ' ' * indent + label.padRight(15);
          final list = recent(values, inner - head.length);
          return paint(head, theme.muted) +
              paint(list.isEmpty ? glyphs.dash : list, theme.text);
        }

        if (!fullLabels) {
          add(
            paint(
              'Latest   ${cat?.latestLabel ?? (checking ? 'Checking...' : 'Unavailable')}',
              strong,
            ),
          );
        }
        add(dataRow('Recent MC', cat?.supported.reversed ?? const []));
        if (cat != null && cat.recentBuilds.isNotEmpty) {
          add(dataRow('${cat.latest} builds', cat.recentBuilds));
        } else {
          final hint = checking
              ? 'Checking ${_platform.label}...'
              : cat?.latest == null
              ? 'Latest unavailable. Press r to retry.'
              : type == 'spigot'
              ? 'BuildTools can take several minutes.'
              : '${_platform.label}   ${cat!.latestLabel}';
          add(paint(inner < 54 ? hint : '   $hint', theme.muted));
        }
        if (showHint) {
          add(
            paint(
              inner < 54
                  ? 'Downloads only update the cache.'
                  : '   Cache only. Apply from a stopped server with Update.',
              theme.muted,
            ),
          );
        }
      }
      if (_software) {
        final fetching = downloads?.pending(type) != null;
        final canDownload = _canDownload(type);
        final label = switch (cat) {
          _ when fetching => type == 'spigot' ? 'Building...' : 'Fetching...',
          _ when checking => '',
          _ when _failedDownloads.contains(type) && canDownload => 'd Retry',
          BuildVersionCatalog(latestCached: true) => 'Cache current',
          _ when !canDownload => '',
          _ when type == 'spigot' => inner < 43 ? 'd Build' : 'd Build Spigot',
          _ => inner < 43 ? 'd Download' : 'd Download latest',
        };
        final other = canDownload
            ? paint(' $label ', theme.bold + theme.selectionBar + theme.accent)
            : paint(label, theme.muted);
        actions(other, download: canDownload, tall: tall);
      } else {
        actions(
          paint(
            inner >= 50 ? 'Enter  Select     Esc  Back' : 'Enter Pick',
            theme.muted,
          ),
        );
      }
    } else if (_catalog == null) {
      add('');
      add(
        paint(
          _error ?? 'Loading Minecraft versions...',
          _error == null ? theme.muted : theme.warn,
        ),
      );
      add('');
      if (_error == null) {
        add(paint('Esc back', theme.muted));
      } else {
        actions('');
      }
    } else {
      final catalog = _catalog!;
      final cached = catalog.cachedFor(_version);
      final info = [
        if (catalog.latestLabel != null) 'Latest ${catalog.latestLabel}',
        if (catalog.metadataUnavailable) 'Latest unavailable',
        if (cached != null)
          'Cached ${serverBuildLabel(type, _version, cached.jarName) ?? formatBuildAge(cached.age)}',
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
      if (lines >= 12) {
        add(
          paint(
            '   $info',
            catalog.needsNewBuild(_version) && cached != null
                ? theme.accent
                : theme.muted,
          ),
        );
      }
      final list = recent(
        catalog.supported.reversed.take(4),
        inner - Ansi.visibleLength(refresh) - 11,
      );
      actions(list.isEmpty ? '' : paint('Recent  $list', theme.muted));
      if (roomy) add('');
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
                  : inner < 46
                  ? hint
                  : '$hint    Esc back'),
          _error == null ? theme.muted : theme.warn,
        ),
      );
    }
    final card = renderPanel(
      title: _software
          ? 'Server software'
          : _setup
          ? 'New server / ${_platform.label}'
          : 'New server',
      badge: badge,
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
            height: b.height,
            colStart: x + b.colStart,
            colEnd: x + b.colEnd,
            kind: b.kind,
          ),
      ],
    );
  }
}
