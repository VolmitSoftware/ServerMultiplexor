import 'dart:async';
import 'dart:math' as math;

import '../../models/build_cache.dart';
import '../../models/build_version_catalog.dart';
import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/button.dart';
import '../../utils/terminal/modal_surface.dart';
import '../../utils/terminal/panel.dart';
import '../../utils/terminal/popup_menu.dart';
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

/// Where a server can be created. [id] is null for this computer.
typedef ServerPlace = ({String? id, String name, bool online});

enum NewServerResult {
  pending,
  cancel,
  submit,

  /// Another machine was picked: [NewServerDialog.place] names it.
  move,
}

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
    this.places = const <ServerPlace>[],
    this.place,
    String? initialType,
  }) : _index = math.max(
         0,
         platforms.indexWhere((p) => p.type == initialType),
       ) {
    scheduleMicrotask(() {
      if (!_showVersions) unawaited(_readAges());
    });
  }

  /// The machines to pick from; empty while there is only this computer.
  final List<ServerPlace> places;

  /// The machine the card is about, null for this computer.
  String? place;
  final List<ServerPlatform> platforms;
  final Future<Map<String, Duration?>> Function() loadAges;
  final Future<BuildVersionCatalog> Function(String) loadVersions;
  final ServerDownloads? downloads;
  final Future<InstalledServerSoftware?> Function(String instance)?
  installedVersion;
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

  /// The platform in focus, and whether the card compares software.
  String get type => _platform.type;
  bool get comparesSoftware => _software;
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
  String? _error, _pressed, _hovered;
  PopupMenu? _menu;
  bool _replace = true;
  late ServerDraft draft;

  /// What the pointer has lit, to redraw only when that changes.
  (String?, String?) get pointed => (_hovered, _menu?.selectedId);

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
    if (instance != null) unawaited(_readInstalled(instance));
    _refreshList();
  }

  Future<void> _readInstalled(String instance) async {
    final int shown = _index;
    try {
      final InstalledServerSoftware? found = await installedVersion?.call(
        instance,
      );
      final int index = platforms.indexWhere(
        (ServerPlatform p) => p.type == found?.type,
      );
      if (index < 0) return;
      _installed = found;
      if (_index == shown) _index = index;
      redraw();
    } catch (_) {
      // The server may have disappeared since the last dashboard sweep.
    }
  }

  ServerPlace get _place =>
      places.firstWhere((ServerPlace item) => item.id == place);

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
      _error = 'Could not load the versions';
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
    final int current = _versions.indexOf(_version);
    _pick(_versions[current < 0 ? 0 : (current + delta) % _versions.length]);
  }

  void _pick(String version) {
    _versionEdited = true;
    _version = version;
    _replace = true;
    _error = null;
  }

  /// Every version, under the one the form holds.
  void _openVersions(List<MonitorHitbox> hits) =>
      _openMenu(hits, 'version', 'Minecraft', <PopupItem>[
        for (final String version in _versions)
          PopupItem(id: version, label: version, checked: version == _version),
      ]);

  void _openPlaces(List<MonitorHitbox> hits) =>
      _openMenu(hits, 'machine', 'Machine', <PopupItem>[
        for (final ServerPlace item in places)
          PopupItem(
            id: item.id ?? '',
            label: item.name,
            value: item.online ? '' : 'offline',
            checked: item.id == place,
            enabled: item.online,
          ),
      ]);

  void _openMenu(
    List<MonitorHitbox> hits,
    String from,
    String title,
    List<PopupItem> items,
  ) {
    final MonitorHitbox? box = hits
        .where((MonitorHitbox box) => box.id == from)
        .firstOrNull;
    if (box == null) return;
    _hovered = null;
    _menu = PopupMenu(
      title: title,
      items: items,
      anchor: (
        top: box.row,
        bottom: box.row + 1,
        start: box.colStart,
        end: box.colEnd,
      ),
    );
  }

  NewServerResult handle(TermEvent event, List<MonitorHitbox> hits) {
    const NewServerResult pending = NewServerResult.pending;
    final TermEventKind key = event.kind;
    if (key == TermEventKind.ctrlC) return NewServerResult.cancel;
    if (_menu case final PopupMenu menu) {
      final String? picked = menu.handle(event);
      if (menu.closed) _menu = null;
      if (picked == null) return pending;
      if (_setup) {
        _pick(picked);
        return pending;
      }
      final String? moved = picked.isEmpty ? null : picked;
      if (moved == place) return pending;
      place = moved;
      return NewServerResult.move;
    }
    if (key == TermEventKind.escape) return _back();
    if (hits.isEmpty) return pending;
    String? clicked;
    if (key == TermEventKind.mouseMove) {
      final String? id = hitTest(hits, row: event.row - 1, col: event.col - 1);
      _hovered = id == 'dismiss' ? null : id;
      return pending;
    }
    if (key == TermEventKind.mouseDown || key == TermEventKind.mouseUp) {
      if (event.button != 0) return pending;
      final String? id = hitTest(hits, row: event.row - 1, col: event.col - 1);
      if (key == TermEventKind.mouseDown) {
        _pressed = id;
        return pending;
      }
      clicked = _pressed;
      _pressed = null;
      if (clicked == null || clicked != id) return pending;
      if (clicked == 'dismiss') return NewServerResult.cancel;
      if (clicked == 'back') return _back();
    } else {
      _hovered = null;
    }
    final int delta = switch (key) {
      TermEventKind.arrowUp || TermEventKind.wheelUp => -1,
      TermEventKind.tab when event.shift => -1,
      TermEventKind.arrowDown ||
      TermEventKind.wheelDown ||
      TermEventKind.tab => 1,
      _ => 0,
    };
    final String shortcut = key == TermEventKind.char ? event.char : '';
    if (clicked == 'refresh' || shortcut == 'r' && _canUseShortcut) {
      if (!_setup) {
        _refreshList();
      } else if (!_checking.containsKey(_platform.type)) {
        unawaited(_configure(refresh: true));
      }
      return pending;
    }
    if (!_setup) {
      if (clicked == 'machine' || shortcut == 'm') {
        _openPlaces(hits);
        return pending;
      }
      if (clicked == 'download' || shortcut == 'd') {
        _download();
        return pending;
      }
      if (clicked != null && clicked != 'select') _index = int.parse(clicked);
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
    if (clicked == 'version' ||
        _field == 0 && shortcut == ' ' && _versions.length > 1) {
      _focus(0);
      _openVersions(hits);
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

  /// Leaves the form for the platforms, and the platforms for the dashboard.
  NewServerResult _back() {
    if (!_setup) return NewServerResult.cancel;
    _request++;
    _setup = false;
    _pressed = _hovered = null;
    return NewServerResult.pending;
  }

  MonitorFrame render(
    MonitorFrame base,
    int columns,
    int lines,
    MonitorTheme theme,
  ) {
    final MonitorGlyphs glyphs = theme.glyphs;
    final int width = math.min(columns - 2, _showVersions && !_setup ? 76 : 64);
    final int inner = width - 4;
    final int x = (columns - width) ~/ 2;
    final List<MonitorHitbox> hits = <MonitorHitbox>[];
    final List<String> content = <String>[];
    final String strong = theme.bold + theme.textStrong;
    String paint(String text, String tone) => theme.paint(text, tone);
    String fit(String text, int size) =>
        Ansi.padVisible(Ansi.ellipsize(text, size, glyphs.ellipsis), size);
    if (columns < 38 || lines < 10) {
      return MonitorFrame(
        rows: modalSurface(
          base: base.rows,
          card: <String>[fit('Needs 38x10. Esc back', columns)],
          columns: columns,
          lines: lines,
          theme: theme,
        ),
        hitboxes: const <MonitorHitbox>[],
      );
    }
    void hit(String id, int row, int start, int end) => hits.add(
      MonitorHitbox(
        id: id,
        row: row,
        colStart: 2 + start,
        colEnd: 2 + end,
        kind: MonitorHitKind.button,
      ),
    );
    void add(String text, {String? id, String? bg}) {
      if (id != null) hit(id, content.length + 1, 0, inner);
      content.add(theme.surface(fit(text, inner), bg ?? theme.panel));
    }

    final bool roomy = lines >= 20;
    final String type = _platform.type;
    final bool checking = _checking.containsKey(type);
    final ButtonSpec refresh = ButtonSpec(
      id: 'refresh',
      label: (_setup ? checking : _refreshing)
          ? 'Checking'
          : _setup && _catalog == null
          ? 'Retry'
          : 'Refresh',
      shortcut: _canUseShortcut ? 'r' : null,
      enabled: !(_setup ? checking : _refreshing),
    );
    final List<ButtonSpec> chips = <ButtonSpec>[
      if (!_setup && _software) _downloadChip(type),
      if (!_setup && !_software)
        const ButtonSpec(id: 'select', label: 'Select', shortcut: 'Enter'),
      refresh,
      const ButtonSpec(id: 'back', label: 'Back', shortcut: 'Esc'),
    ];
    String? badge;

    if (!_setup) {
      badge = _platformRows(
        inner: inner,
        lines: lines,
        roomy: roomy,
        theme: theme,
        fit: fit,
        add: add,
        hit: (String id, int start, int end) =>
            hit(id, content.length, start, end),
      );
    } else if (_catalog == null) {
      add('');
      add(
        paint(
          _error ?? 'Loading the versions${glyphs.ellipsis}',
          _error == null ? theme.muted : theme.warn,
        ),
      );
      add('');
    } else {
      final BuildVersionCatalog catalog = _catalog!;
      final BuildCacheEntry? cached = catalog.cachedFor(_version);
      final String info = <String>[
        if (catalog.latestLabel != null) 'Latest ${catalog.latestLabel}',
        if (catalog.metadataUnavailable) 'Latest unavailable',
        if (cached != null)
          'Cached ${serverBuildLabel(type, _version, cached.jarName) ?? formatBuildAge(cached.age)}',
      ].join('   ');
      if (roomy) add('');
      void field(int n, String label) {
        final bool focused = _field == n;
        add(
          paint(focused ? ' ${glyphs.selector} ' : '   ', theme.accent) +
              (Ansi.strip(label) == label
                  ? paint(label, focused ? strong : theme.text)
                  : label),
          id: '$n',
          bg: focused
              ? theme.selectionBar
              : _hovered == '$n'
              ? theme.hoverBar
              : theme.alternateRow,
        );
      }

      String value(String text, int n) {
        final int max = inner - (n == 0 ? 24 : 16);
        final String shown = text + (_field == n && !_replace ? '_' : '');
        return shown.length <= max
            ? shown
            : glyphs.ellipsis + shown.substring(shown.length - max + 1);
      }

      final String version = value(_version, 0);
      if (_versions.length > 1) {
        final ButtonRowRender picker = layoutChips(
          buttons: <ButtonSpec>[
            const ButtonSpec(id: 'prev', label: '<'),
            ButtonSpec(id: 'version', label: version, menu: true),
            const ButtonSpec(id: 'next', label: '>'),
          ],
          width: inner - 15,
          theme: theme,
          hoveredId: _hovered,
          pressedId: _pressed,
        );
        field(
          0,
          paint('Minecraft   ', _field == 0 ? strong : theme.text) + picker.row,
        );
        for (final ButtonSpan span in picker.spans) {
          hit(span.id, content.length, 15 + span.colStart, 15 + span.colEnd);
        }
      } else {
        field(0, 'Minecraft   $version');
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
      if (roomy) add('');
      field(1, 'Name        ${value(_name, 1)}');
      if (roomy) add('');
      field(
        2,
        '[${_shared ? "x" : " "}] ${_hybrid ? "Forge mods" : "Shared drop-ins and ops"}',
      );
      if (_hybrid) field(3, '[${_plugins ? "x" : " "}] Plugin drop-ins');
      if (lines >= 14) add('');
      final List<String> submit = renderActionButton(
        button: ButtonSpec(
          id: '$_submit',
          label: !_hybrid && !_shared
              ? 'Continue to isolated setup'
              : 'Create server',
        ),
        key: '',
        text: !_hybrid && !_shared
            ? 'Continue to isolated setup'
            : 'Create server',
        width: inner,
        theme: theme,
        primary: _field == _submit,
        active: _hovered == '$_submit',
      );
      if (_field == _submit && theme.primaryButton.isEmpty) {
        submit[1] = '${glyphs.selector}${Ansi.skipVisible(submit[1], 1)}';
      }
      for (final String row in lines >= 17 ? submit : <String>[submit[1]]) {
        add(row, id: '$_submit');
      }
      if (_error != null || lines >= 14) {
        add(paint(_error ?? '', theme.warn));
      }
    }
    final CardRender rendered = renderCard(
      title: _software
          ? 'Server software'
          : !_setup
          ? 'New server'
          : place == null
          ? 'New server / ${_platform.label}'
          : 'New server on ${_place.name} / ${_platform.label}',
      badge: badge,
      content: content,
      buttons: chips,
      width: width,
      theme: theme,
      primaryId: 'download',
      hoveredId: _hovered,
      pressedId: _pressed,
    );
    final List<String> card = rendered.rows;
    for (final ButtonSpan span in rendered.spans) {
      hit(span.id, card.length - 1, span.colStart - 2, span.colEnd - 2);
    }
    final int y = (lines - card.length) ~/ 2;
    final List<String> output = modalSurface(
      base: base.rows,
      card: card,
      columns: columns,
      lines: lines,
      theme: theme,
    );
    MonitorHitbox scrim(int row, int start, int end) => MonitorHitbox(
      id: 'dismiss',
      row: row,
      colStart: start,
      colEnd: end,
      kind: MonitorHitKind.modalScrim,
    );
    return MonitorFrame(
      rows: _menu?.render(output, columns, lines, theme) ?? output,
      hitboxes: <MonitorHitbox>[
        for (int i = 0; i < lines; i++)
          if (i < y || i >= y + card.length)
            scrim(i, 0, columns)
          else ...<MonitorHitbox>[scrim(i, 0, x), scrim(i, x + width, columns)],
        for (final MonitorHitbox box in hits)
          MonitorHitbox(
            id: box.id,
            row: y + box.row,
            colStart: x + box.colStart,
            colEnd: x + box.colEnd,
            kind: box.kind,
          ),
      ],
    );
  }

  ButtonSpec _downloadChip(String type) {
    final bool can = _canDownload(type);
    return ButtonSpec(
      id: 'download',
      label: downloads?.pending(type) != null
          ? type == 'spigot'
                ? 'Building'
                : 'Fetching'
          : _catalogs[type]?.latestCached == true
          ? 'Up to date'
          : can && _failedDownloads.contains(type)
          ? 'Retry'
          : type == 'spigot'
          ? 'Build'
          : 'Download',
      shortcut: can ? 'd' : null,
      enabled: can,
    );
  }

  /// The platforms with their cached builds, or cached against latest once
  /// the versions were asked for. Returns which rows are shown when not all.
  String? _platformRows({
    required int inner,
    required int lines,
    required bool roomy,
    required MonitorTheme theme,
    required String Function(String text, int size) fit,
    required void Function(String text, {String? id, String? bg}) add,
    required void Function(String id, int start, int end) hit,
  }) {
    final MonitorGlyphs glyphs = theme.glyphs;
    final String strong = theme.bold + theme.textStrong;
    String paint(String text, String tone) => theme.paint(text, tone);
    final bool compare = _showVersions;
    final bool wide = inner >= 64;
    final bool fullLabels = inner >= 48;
    final int stride = compare
        ? 1
        : ((lines - (places.isEmpty ? 10 : 12)) ~/ platforms.length).clamp(
            1,
            3,
          );
    final InstalledServerSoftware? installed = lines >= 14 ? _installed : null;
    final bool topPadding = installed != null || roomy;
    // Reserve the frame, headings and details before scrolling.
    final int available =
        lines -
        3 -
        (topPadding ? 1 : 0) -
        (places.isEmpty
            ? 0
            : roomy
            ? 2
            : 1) -
        (roomy ? 1 : 0) -
        (compare ? (fullLabels ? 2 : 3) : 0);
    final int count = math.min(platforms.length, available ~/ stride);
    final int start = (_index - count + 1).clamp(0, _index);
    final int nameWidth = compare ? (wide ? 15 : 12) : (inner >= 46 ? 16 : 13);
    final int versionWidth = (inner - nameWidth - (wide ? 10 : 0)) ~/ 2;
    String cell(String text, {bool short = false}) {
      // A long loader version or build ID distinguishes the two columns.
      final String shown = short ? text.split(' ').last : text;
      return '${fit(shown, versionWidth - 1)} ';
    }

    if (installed != null) {
      final String label = platforms
          .firstWhere((ServerPlatform p) => p.type == installed.type)
          .label;
      add(
        paint(inner < 54 ? 'Installed  ' : '   Installed      ', theme.muted) +
            paint('$label ${installed.version}', strong) +
            paint('   ${installed.name}', theme.muted),
      );
    } else if (roomy) {
      add('');
    }
    if (places.isNotEmpty) {
      final String head = '   Machine'.padRight(nameWidth);
      final ButtonRowRender picker = layoutChips(
        buttons: <ButtonSpec>[
          ButtonSpec(
            id: 'machine',
            label: _place.name,
            shortcut: 'm',
            menu: true,
          ),
        ],
        width: inner - nameWidth,
        theme: theme,
        hoveredId: _hovered,
        pressedId: _pressed,
      );
      add(paint(head, theme.muted) + picker.row);
      for (final ButtonSpan span in picker.spans) {
        hit(span.id, nameWidth + span.colStart, nameWidth + span.colEnd);
      }
      if (roomy) add('');
    }
    final String headings = compare
        ? cell('Cached') + cell('Latest') + (wide ? 'Status' : '')
        : '${inner >= 46 ? 'Content'.padRight(18) : ''}Build cache';
    add(paint(fit('   Platform', nameWidth) + headings, theme.muted));
    for (int i = start; i < start + count; i++) {
      final ServerPlatform platform = platforms[i];
      final bool selected = _index == i;
      final String name =
          paint(selected ? ' ${glyphs.selector} ' : '   ', theme.accent) +
          paint(
            fit(platform.label, nameWidth - 3),
            selected ? strong : theme.text,
          );
      final String detail;
      if (compare) {
        final BuildVersionCatalog? catalog = _catalogs[platform.type];
        final String? cached = catalog?.cachedLabel;
        final String? latest = catalog?.latestLabel;
        final bool busy = _checking.containsKey(platform.type);
        final bool short =
            (cached?.length ?? 0) >= versionWidth ||
            (latest?.length ?? 0) >= versionWidth;
        final (String status, String tone) = switch (catalog) {
          _ when downloads?.pending(platform.type) != null => (
            'Fetching',
            theme.accent,
          ),
          _ when busy => ('Checking', theme.muted),
          _ when _failedDownloads.contains(platform.type) => (
            'Failed',
            theme.crit,
          ),
          null || BuildVersionCatalog(latest: null) => ('Offline', theme.warn),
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
        final Duration? age = _ages?[platform.type];
        final String label = _ageError
            ? 'Unavailable'
            : _ages == null
            ? 'Checking'
            : age == null
            ? 'Not cached'
            : formatBuildAge(age);
        final String tone = age == null
            ? theme.faint
            : age <= BuildCachePolicy.ttl
            ? theme.ok
            : theme.warn;
        detail =
            (inner >= 46
                ? paint(platform.content.padRight(18), theme.muted)
                : '') +
            paint(label, tone);
      }
      for (int k = 0; k < stride; k++) {
        add(
          k == stride ~/ 2 ? name + detail : '',
          id: '$i',
          bg: selected
              ? theme.selectionBar
              : _hovered == '$i'
              ? theme.hoverBar
              : i.isEven
              ? theme.alternateRow
              : theme.panel,
        );
      }
    }
    if (roomy) add('');
    if (compare) {
      final BuildVersionCatalog? catalog = _catalogs[_platform.type];
      final bool checking = _checking.containsKey(_platform.type);
      void data(String label, Iterable<String> values) {
        final String head = '${fullLabels ? '   ' : ''}${label.padRight(12)}';
        final String list = _whole(values, inner - head.length);
        add(
          paint(head, theme.muted) +
              paint(
                list.isNotEmpty
                    ? list
                    : checking
                    ? 'Checking'
                    : glyphs.dash,
                list.isEmpty ? theme.muted : theme.text,
              ),
        );
      }

      if (!fullLabels) {
        data('Latest', <String>[?catalog?.latestLabel]);
      }
      data('Minecraft', catalog?.supported.reversed ?? const <String>[]);
      data('Builds', catalog?.recentBuilds ?? const <String>[]);
    }
    return count < platforms.length
        ? '${start + 1}-${start + count}/${platforms.length}'
        : null;
  }

  /// As many of [values] as fit [room], never a split build number.
  static String _whole(Iterable<String> values, int room) {
    final List<String> shown = <String>[];
    int left = room;
    for (final String value in values.take(6)) {
      if (value.length > left) break;
      shown.add(value);
      left -= value.length + 2;
    }
    return shown.join('  ');
  }
}
