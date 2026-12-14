part of 'interactive_wizard.dart';

enum _ConnectionItem {
  url('Panel URL'),
  client('Client API key'),
  application('Application key'),
  name('Display name'),
  ca('CA certificate'),
  test('Test connection'),
  save('Save & connect'),
  back('Back');

  const _ConnectionItem(this.label);
  final String label;
  bool get masked => this == client || this == application;
  bool get field => index < test.index;
}

typedef RemoteConnectionAction<T> =
    Future<T> Function(
      PterodactylProfile profile, {
      required PterodactylCredential clientCredential,
      PterodactylCredential? applicationCredential,
    });

typedef RemoteConnectionResult = ({
  PterodactylVerification verification,
  String? server,
});

/// A single unsaved draft. Navigation never initiates a network request.
final class RemoteConnectionForm {
  RemoteConnectionForm({
    required this.profiles,
    required this.test,
    required this.save,
    this.terminal = const DartProjectTerminal(),
    MonitorTheme? theme,
  }) : theme = theme ?? Ui.theme;

  final List<PterodactylProfile> profiles;
  final RemoteConnectionAction<void> test;
  final RemoteConnectionAction<PterodactylVerification> save;
  final ProjectTerminal terminal;
  final MonitorTheme theme;

  final _fields = {
    for (final item in _ConnectionItem.values.where((i) => i.field))
      item: <String>[],
  };
  final _hits = <int, List<ButtonSpan>>{};
  _ConnectionItem _focus = _ConnectionItem.url;
  _ConnectionItem? _pressed;
  int _cursor = 0;
  int _cardLeft = 0, _cardTop = 0;
  String? _previous;
  String? _origin;
  String _message = '';
  bool _error = false;
  bool _busy = false;
  bool _closed = false;
  RemoteConnectionResult? _result;

  String _value(_ConnectionItem item) => _fields[item]!.join().trim();

  void _select(_ConnectionItem item) {
    if (_focus == _ConnectionItem.url && item != _focus) {
      _loadDefaults();
    }
    _focus = item;
    _cursor = _fields[item]?.length ?? 0;
  }

  void _loadDefaults() {
    final Uri origin;
    try {
      origin = PterodactylPanelAddress.parse(
        _value(_ConnectionItem.url),
      ).origin;
    } on FormatException {
      return;
    }
    if (origin.origin == _origin) return;
    final existing = profiles
        .where((p) => p.origin == origin.origin)
        .firstOrNull;
    if (_origin != null) {
      // A key entered for one panel must never follow an edit to another.
      _fields[_ConnectionItem.client]!.clear();
      _fields[_ConnectionItem.application]!.clear();
      _message = 'Panel changed. Enter the keys for this panel.';
    }
    void preset(_ConnectionItem item, String? value) {
      // A user may fill in the optional fields before entering a URL.
      if (_origin == null && _fields[item]!.isNotEmpty) return;
      _fields[item] = (value ?? '').runes.map(String.fromCharCode).toList();
    }

    preset(_ConnectionItem.ca, existing?.trustedCertificatePath);
    preset(_ConnectionItem.name, existing?.name);
    _origin = origin.origin;
    if (existing != null) {
      _message = 'Save updates the existing connection for $_origin.';
    }
  }

  Future<RemoteConnectionResult?> run() async {
    if (!terminal.hasTerminal) {
      throw StateError('Connection setup requires a terminal.');
    }
    try {
      terminal.activate();
      int width = -1, height = -1;
      bool dirty = true;
      while (!_closed) {
        if (dirty || width != terminal.columns || height != terminal.lines) {
          width = terminal.columns;
          height = terminal.lines;
          _draw(width, height);
        }
        final event = terminal.readEventTimeout(
          const Duration(milliseconds: 100),
        );
        dirty = event != null && event.kind != TermEventKind.mouseMove;
        if (dirty) await _handle(event);
        await Future<void>.delayed(Duration.zero);
      }
      return _result;
    } on TermInputUnavailable {
      throw PromptInputUnavailable(
        'Input stream lost during connection setup.',
      );
    } finally {
      _fields.clear();
      terminal.restore();
    }
  }

  _ConnectionItem? _hit(TermEvent event) {
    final column = event.col - 1 - _cardLeft;
    for (final span
        in _hits[event.row - 1 - _cardTop] ?? const <ButtonSpan>[]) {
      if (column >= span.colStart && column < span.colEnd) {
        return _ConnectionItem.values.byName(span.id);
      }
    }
    return null;
  }

  Future<void> _handle(TermEvent event) async {
    if (event.kind == TermEventKind.escape ||
        event.kind == TermEventKind.ctrlC) {
      _closed = true;
      return;
    }
    if (_hits.isEmpty || _busy) return;
    final field = _fields[_focus];
    void step(int delta) => _select(
      _ConnectionItem.values[(_focus.index + delta) %
          _ConnectionItem.values.length],
    );
    switch (event.kind) {
      case TermEventKind.mouseDown:
        _pressed = event.button == 0 ? _hit(event) : null;
      case TermEventKind.mouseUp:
        final item = _pressed;
        _pressed = null;
        if (event.button != 0 || item == null || item != _hit(event)) return;
        _select(item);
        if (!item.field) await _activate();
      case TermEventKind.tab:
      case TermEventKind.arrowDown:
        step(1);
      case TermEventKind.arrowUp:
        step(-1);
      case TermEventKind.enter:
        if (_focus.field) {
          step(1);
        } else {
          await _activate();
        }
      case TermEventKind.arrowLeft:
      case TermEventKind.arrowRight:
        final delta = event.kind == TermEventKind.arrowLeft ? -1 : 1;
        if (field == null) {
          step(delta);
        } else {
          _cursor = (_cursor + delta).clamp(0, field.length);
        }
      case TermEventKind.home:
        _cursor = 0;
      case TermEventKind.end:
        _cursor = field?.length ?? 0;
      case TermEventKind.char:
      case TermEventKind.backspace:
      case TermEventKind.delete:
        if (field == null) return;
        _error = false;
        _message = '';
        if (event.kind == TermEventKind.char) {
          for (final rune in event.char.runes) {
            if (rune >= 32 && (rune < 127 || rune > 159)) {
              field.insert(_cursor++, String.fromCharCode(rune));
            }
          }
        } else if (event.alt && event.kind == TermEventKind.backspace) {
          field.clear();
          _cursor = 0;
        } else if (event.kind == TermEventKind.backspace && _cursor > 0) {
          field.removeAt(--_cursor);
        } else if (event.kind == TermEventKind.delete &&
            _cursor < field.length) {
          field.removeAt(_cursor);
        }
      default:
        break;
    }
  }

  PterodactylCredential _credential(
    _ConnectionItem item,
    PterodactylCredentialRole role,
  ) {
    final value = _value(item);
    if (value.isEmpty) throw FormatException('Enter a ${item.label}.');
    final credential = PterodactylCredential(value);
    if (!pterodactylCredentialMatchesRole(credential, role)) {
      throw FormatException('Use the ${item.label} in this field.');
    }
    return credential;
  }

  String? _certificate() {
    final raw = _value(_ConnectionItem.ca);
    if (raw.isEmpty) return null;
    final paths = File(raw).existsSync() ? [raw] : remoteUploadPaths(raw);
    if (paths.length != 1) {
      throw const FormatException('Choose a single PEM certificate.');
    }
    final path = File(
      InteractiveWizard._expandHome(
        paths.single,
        Platform.environment['HOME'] ?? '',
      ),
    ).absolute.path;
    final problem = pterodactylCertificateFileProblem(path);
    if (problem != null) throw FormatException(problem);
    return path;
  }

  Future<void> _activate() async {
    if (_focus == _ConnectionItem.back) {
      _closed = true;
      return;
    }
    final testing = _focus == _ConnectionItem.test;
    var field = _ConnectionItem.url;
    try {
      final address = PterodactylPanelAddress.parse(_value(field));
      field = _ConnectionItem.client;
      final client = _credential(field, PterodactylCredentialRole.client);
      field = _ConnectionItem.application;
      final application = _value(field).isEmpty
          ? null
          : _credential(field, PterodactylCredentialRole.application);
      field = _ConnectionItem.ca;
      final certificate = _certificate();
      field = _ConnectionItem.name;
      final name = _value(field);
      final profile = PterodactylProfile.forConnect(
        existing: profiles,
        origin: address.origin,
        name: name.isEmpty ? null : name,
        trustedCertificatePath: certificate,
        keepTrustedCertificate: false,
      );
      _busy = true;
      _error = false;
      _message = testing
          ? 'Testing ${profile.origin}...'
          : 'Verifying and saving ${profile.origin}...';
      _draw(terminal.columns, terminal.lines);
      if (testing) {
        await test(
          profile,
          clientCredential: client,
          applicationCredential: application,
        );
        _message = application == null
            ? 'Client connection verified. Draft unsaved.'
            : 'Client and Application access verified. Draft unsaved.';
      } else {
        final verification = await save(
          profile,
          clientCredential: client,
          applicationCredential: application,
        );
        _result = (
          verification: verification,
          server: address.serverIdentifier,
        );
        _closed = true;
      }
    } catch (error) {
      if (_busy) {
        field = switch (remoteConnectRetryOptions(error).first) {
          RemoteConnectRetry.trustCertificate => _ConnectionItem.ca,
          RemoteConnectRetry.reenterKey =>
            error is PterodactylApiException &&
                    error.uri.path.startsWith('/api/application/')
                ? _ConnectionItem.application
                : _ConnectionItem.client,
          _ => _ConnectionItem.url,
        };
      }
      _error = true;
      _message = switch (error) {
        FormatException() when !_busy => error.message,
        PterodactylApiException() => pterodactylApiErrorMessage(
          error.statusCode,
          null,
        ),
        PterodactylException() => error.message,
        _ =>
          testing
              ? 'Connection test failed. Check the panel settings.'
              : 'Could not save the connection. Check the panel and credential store.',
      };
      for (final item in _fields.keys.where((i) => i.masked)) {
        final value = _value(item);
        if (value.isNotEmpty) _message = _message.replaceAll(value, '********');
      }
      _select(field);
    } finally {
      _busy = false;
    }
  }

  String _hint() => switch (_focus) {
    _ConnectionItem.url =>
      'Enter a panel host or paste a server link. HTTPS is required.',
    _ConnectionItem.client =>
      'Create a Client key at ${_origin ?? 'https://your.panel'}/account/api',
    _ConnectionItem.application =>
      'Optional. Used for administration and server creation.',
    _ConnectionItem.name => 'Optional. Defaults to the panel host.',
    _ConnectionItem.ca => 'Optional PEM file. Leave blank for system trust.',
    _ConnectionItem.test => 'Checks the panel and entered keys without saving.',
    _ConnectionItem.save =>
      'Verifies the keys, saves the profile and makes it active.',
    _ConnectionItem.back => 'Discard the draft and return.',
  };

  String _fieldText(_ConnectionItem item, int width) {
    final field = _fields[item]!;
    final hint = switch (item) {
      _ConnectionItem.url => 'panel.example.com',
      _ConnectionItem.client => 'Required',
      _ConnectionItem.application => 'Optional',
      _ConnectionItem.name =>
        _origin == null ? 'Optional' : Uri.parse(_origin!).host,
      _ConnectionItem.ca => 'System trust',
      _ => '',
    };
    if (field.isEmpty) {
      return theme.paint('${item == _focus ? '|' : ' '} $hint', theme.muted);
    }
    if (item.masked && item != _focus) {
      return theme.paint('********', theme.textStrong);
    }
    if (item != _focus) return _safeRemoteText(field.join());
    final view = promptFieldView(
      field,
      cursor: _cursor,
      width: width,
      masked: item.masked,
    );
    final before = Ansi.visibleLength(view.text) - view.back;
    return Ansi.clipVisible(view.text, before) +
        theme.paint('|', theme.accent) +
        Ansi.skipPlainColumns(view.text, before);
  }

  void _draw(int columns, int lines) {
    final base = PromptLayer.current?.base;
    final modal = base != null && columns >= 44 && lines >= 13;
    final width = modal ? (columns - 4).clamp(44, 84) : columns;
    final height = modal ? (lines - 2).clamp(13, 26) : lines;
    _cardLeft = (columns - width) ~/ 2;
    _cardTop = (lines - height) ~/ 2 + (modal ? 1 : 0);
    _hits.clear();
    if (width < 1 || height < 1) return;
    String fit(String line, int n) =>
        Ansi.padVisible(Ansi.ellipsize(line, n, theme.glyphs.ellipsis), n);
    final rows = <String>[];
    final strong = '${theme.bold}${theme.accent}';
    if (width < 44 || height < 13) {
      rows.add('Resize to 44 x 13 or press Esc to go back.');
    } else {
      final inner = math.min(width - 4, 96);
      final left = (width - inner) ~/ 2;
      final tall = height >= 16;
      final stride = ((height - (tall ? 11 : 8)) ~/ _fields.length).clamp(1, 3);
      void line(String text, {String? background}) {
        rows.add(
          ' ' * (modal ? 0 : left) +
              theme.surface(
                fit(text, inner),
                background ?? (modal ? theme.panel : theme.canvas),
              ),
        );
      }

      final offset = modal ? 0 : ((height - 26) ~/ 3).clamp(0, 8);
      if (modal) {
        if (height >= 16) rows.add('');
      } else {
        if (height >= 26) rows.add('');
        rows.addAll(List.filled(offset, ''));
        line(theme.paint('MULTIPLEXOR  /  REMOTE', strong));
        line(theme.paint(theme.glyphs.frameH * inner, theme.divider));
        line(theme.paint('New connection', '${theme.bold}${theme.textStrong}'));
        if (height >= 22) rows.add('');
      }
      for (final item in _fields.keys) {
        final active = item == _focus;
        for (int i = 0; i < stride; i++) {
          _hits[rows.length] = [
            ButtonSpan(id: item.name, colStart: left, colEnd: left + inner),
          ];
          final text = i != (stride - 1) ~/ 2
              ? ''
              : ' ${active ? theme.glyphs.selector : ' '} ${theme.paint(item.label.padRight(18), active ? strong : theme.muted)}${_fieldText(item, inner - 22)}';
          line(text, background: active ? theme.selectionBar : theme.panel);
        }
      }
      final actionRows = tall ? 3 : 1;
      while (rows.length < height - actionRows - (modal ? 5 : 4) - offset) {
        rows.add('');
      }
      line(theme.paint(_safeRemoteText(_hint()), theme.muted));
      line(
        theme.paint(
          _safeRemoteText(_message),
          _error
              ? theme.danger
              : _busy
              ? theme.accent
              : theme.ok,
        ),
      );
      final focused = _pressed ?? _focus;
      String actionLabel(_ConnectionItem item) {
        final text = inner < 54
            ? switch (item) {
                _ConnectionItem.test => 'Test',
                _ConnectionItem.save => 'Save',
                _ => 'Back',
              }
            : item.label;
        return item == focused ? '${theme.glyphs.selector} $text' : '  $text';
      }

      final buttons = [
        for (final item in [
          _ConnectionItem.test,
          _ConnectionItem.save,
          _ConnectionItem.back,
        ])
          ButtonSpec(id: item.name, label: actionLabel(item), enabled: !_busy),
      ];
      final actions = layoutActions(
        buttons: buttons,
        width: inner,
        theme: theme,
        tall: tall,
        showShortcuts: false,
        primaryId: _focus.field ? 'save' : _focus.name,
        pressedId: _pressed?.name,
      );
      for (final row in actions) {
        _hits[rows.length] = [
          for (final span in row.spans)
            ButtonSpan(
              id: span.id,
              colStart: left + span.colStart,
              colEnd: left + span.colEnd,
            ),
        ];
        line(row.row);
      }
      line(theme.paint('Tab next    Enter select    Esc back', theme.muted));
    }
    final bodyHeight = modal ? height - 2 : height;
    while (rows.length < bodyHeight) {
      rows.add('');
    }
    final next =
        (modal
                ? modalSurface(
                    base: base,
                    card: renderPanel(
                      title: 'New connection',
                      content: rows,
                      width: width,
                      theme: theme,
                      emphasis: PanelEmphasis.active,
                    ),
                    columns: columns,
                    lines: lines,
                    theme: theme,
                  )
                : rows
                      .take(height)
                      .map(
                        (row) => theme.surface(fit(row, width), theme.canvas),
                      ))
            .join('\n');
    final patch = renderTerminalPatch(previous: _previous, next: next);
    if (patch.isNotEmpty) {
      terminal.write(synchronizeTerminalPatch(patch.replaceAll('\n', '\r\n')));
    }
    _previous = next;
  }
}
