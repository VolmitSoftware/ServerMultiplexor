import 'dart:math' as math;

import '../../utils/native_directory_picker.dart';
import '../../utils/terminal/ansi.dart';
import '../../utils/terminal/button.dart';
import '../../utils/terminal/frame_patch.dart';
import '../../utils/terminal/space.dart';
import '../../utils/prompt/prompt_layer.dart';
import '../../utils/terminal/panel.dart';
import '../../utils/terminal/term_events.dart';
import '../../utils/terminal/term_io.dart';
import '../../utils/terminal/theme.dart';
import '../machines/machine.dart';
import 'project_dashboard_model.dart';
import 'project_remote.dart';
import 'project_terminal.dart';

enum ProjectDestinationEditAction { save, remove, deliver }

class ProjectDestinationEdit {
  const ProjectDestinationEdit({
    required this.action,
    this.arguments = const <String>[],
    this.destination,
  });

  final ProjectDestinationEditAction action;
  final List<String> arguments;
  final Map<String, Object?>? destination;
}

enum _DestinationField {
  location,
  name,
  kind,
  machine,
  address,
  platform,
  minecraft,
  folder,
  restart,
  auto,
}

enum _DestinationPending { back, remove, select, create }

typedef ProjectDirectoryPicker =
    Future<String?> Function({String? initialDirectory});

/// Picks a panel server for a remote destination, starting from
/// [connection]; null when the person backs out.
typedef ProjectServerPicker =
    Future<ProjectRemotePick?> Function(String? connection);

class ProjectDestinationEditor {
  ProjectDestinationEditor({
    required List<Map<String, Object?>> destinations,
    bool canDeliver = false,
    bool newDestination = false,
    this.space,
    ProjectTerminal? terminal,
    MonitorTheme? theme,
    ProjectDirectoryPicker? directoryPicker,
    List<ProjectRemoteConnection> connections =
        const <ProjectRemoteConnection>[],
    String? activeConnection,
    String? connectionsError,
    ProjectServerPicker? pickServer,
    List<Machine> machines = const <Machine>[],
  }) : _destinations = destinations
           .map(Map<String, Object?>.from)
           .toList(growable: false),
       _canDeliver = canDeliver,
       _terminal = terminal ?? const DartProjectTerminal(),
       _theme = (theme ?? MonitorTheme.cached).withTransparency(
         space?.transparent ?? false,
       ),
       _directoryPicker =
           directoryPicker ?? NativeDirectoryPicker().pickDirectory,
       _connections = connections,
       _activeConnection = activeConnection,
       _connectionsError = connectionsError,
       _pickServer = pickServer,
       _machines = machines {
    _load(newDestination || destinations.isEmpty ? -1 : 0);
    _notice = connectionsError ?? '';
  }

  String get _noConnection => _connectionsError ?? projectNoRemoteConnection;

  static const List<String> _kinds = <String>[
    'directory',
    'instance',
    'dropins',
    'remote',
  ];

  final List<Map<String, Object?>> _destinations;
  final bool _canDeliver;
  final SpaceBackground? space;
  final ProjectTerminal _terminal;
  final MonitorTheme _theme;
  final ProjectDirectoryPicker _directoryPicker;
  final List<ProjectRemoteConnection> _connections;
  final String? _activeConnection;

  /// Why saved Remote connections could not be read, shown in their place.
  final String? _connectionsError;
  final ProjectServerPicker? _pickServer;
  final List<Machine> _machines;
  final Map<int, List<ButtonSpan>> _hits = <int, List<ButtonSpan>>{};
  int _selected = -1;
  String _name = '';
  String _kind = 'directory';

  /// ID of the machine that gets the jars, empty for this computer.
  String _machine = '';
  String _path = '';
  String _instance = '';
  String _platform = 'any';
  String _minecraft = '';
  String _connection = '';
  String _server = '';
  String _serverName = '';
  String _folder = 'plugins';
  bool _restart = false;
  bool _auto = true;
  List<String> _baseline = <String>[];
  _DestinationField _focus = _DestinationField.name;
  _DestinationField? _editing;
  List<int> _editRunes = <int>[];
  int _cursor = 0;
  String _notice = '';
  _DestinationPending? _pending;
  int _pendingSelection = -1;
  String? _pressed;
  String? _hovered;
  String? _previousFrame;
  final _motion = Stopwatch();
  int _lastWidth = 0;
  int _lastHeight = 0;
  bool _active = false;
  ProjectDestinationEdit? _result;

  List<String> get _values => <String>[
    _name,
    _kind,
    _machine,
    _path,
    _instance,
    _platform,
    _minecraft,
    _connection,
    _server,
    _folder,
    '$_restart',
    '$_auto',
  ];

  bool get _remote => _kind == 'remote';

  bool get _choosesMachine =>
      (_kind == 'instance' || _kind == 'dropins') &&
      (_machines.isNotEmpty || _machine.isNotEmpty);

  bool get _dirty {
    List<String> values = _values;
    for (int index = 0; index < values.length; index++) {
      if (values[index] != _baseline[index]) return true;
    }
    return false;
  }

  List<String> get _platforms => <String>[
    if (_kind == 'directory') 'any',
    'plugin',
    'fabric',
    'forge',
    'neoforge',
    if (_kind != 'dropins') ...<String>['velocity', 'bungee'],
  ];

  /// The form rows for the current kind, top to bottom.
  List<_DestinationField> get _formFields => <_DestinationField>[
    _DestinationField.name,
    _DestinationField.kind,
    if (_choosesMachine) _DestinationField.machine,
    _DestinationField.address,
    _DestinationField.platform,
    _DestinationField.minecraft,
    if (_remote) ...<_DestinationField>[
      _DestinationField.folder,
      _DestinationField.restart,
    ],
    _DestinationField.auto,
  ];

  List<_DestinationField> get _fields => <_DestinationField>[
    _DestinationField.location,
    for (_DestinationField field in _formFields)
      if ((field != _DestinationField.name || _selected < 0) &&
          (field != _DestinationField.address || _kind != 'dropins'))
        field,
  ];

  bool get _deliverEnabled => _canDeliver && _selected >= 0 && !_dirty;

  String get _connectionName =>
      _connections
          .where((ProjectRemoteConnection item) => item.id == _connection)
          .firstOrNull
          ?.name ??
      _connection;

  static String _defaultFolder(String platform) =>
      <String>{'plugin', 'velocity', 'bungee'}.contains(platform)
      ? 'plugins'
      : 'mods';

  Future<ProjectDestinationEdit?> run() async {
    if (!_terminal.hasTerminal) {
      throw StateError('Destination editing requires a terminal.');
    }
    _active = true;
    _result = null;
    _pressed = null;
    _previousFrame = null;
    try {
      _terminal.activate();
      if (space?.active(_theme) ?? false) _motion.start();
      final ProjectFramePace pace = ProjectFramePace();
      while (_active) {
        if (pace.due) {
          _render();
          pace.drawn();
        }
        TermEvent? event = _terminal.readEventTimeout(
          const Duration(milliseconds: 40),
        );
        pace.read(event);
        if (event != null) await _handle(event);
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    } on TermInputUnavailable {
      _active = false;
    } finally {
      _active = false;
      _motion.stop();
      _terminal.restore();
    }
    return _result;
  }

  void _load(int index) {
    _selected = index;
    Map<String, Object?>? saved = index < 0 ? null : _destinations[index];
    _name = projectText(saved?['name']);
    _kind = projectText(saved?['kind'] ?? 'directory');
    _machine = projectText(saved?['machine']);
    _path = _kind == 'directory' ? projectText(saved?['path']) : '';
    _instance = projectText(saved?['instance']);
    _platform = projectText(saved?['platform'] ?? 'any');
    if (!_platforms.contains(_platform)) _platform = _platforms.first;
    _minecraft = projectText(saved?['minecraft']);
    _connection = projectText(saved?['connection'] ?? _activeConnection);
    _server = projectText(saved?['server']);
    _serverName = projectText(saved?['serverName']);
    _folder = projectText(saved?['directory'] ?? _defaultFolder(_platform));
    _restart = saved?['restart'] == true;
    _auto = saved?['auto'] != false;
    _baseline = _values;
    _focus = index < 0 ? _DestinationField.name : _DestinationField.location;
    _editing = null;
    _pending = null;
    _notice = '';
  }

  String _value(_DestinationField field) => switch (field) {
    _DestinationField.name => _name,
    _DestinationField.address => _kind == 'instance' ? _instance : _path,
    _DestinationField.minecraft => _minecraft,
    _ => '',
  };

  void _setValue(_DestinationField field, String value) {
    switch (field) {
      case _DestinationField.name:
        _name = value;
      case _DestinationField.address:
        if (_kind == 'instance') {
          _instance = value;
        } else {
          _path = value;
        }
      case _DestinationField.minecraft:
        _minecraft = value;
      default:
        break;
    }
  }

  void _beginEdit(_DestinationField field) {
    if (!_fields.contains(field)) return;
    _focus = field;
    _editing = field;
    _editRunes = _value(field).runes.toList();
    _cursor = _editRunes.length;
    _notice = '';
  }

  void _commitEdit() {
    if (_editing == null) return;
    _setValue(_editing!, String.fromCharCodes(_editRunes));
    _editing = null;
    _notice = '';
  }

  void _moveFocus(int step) {
    _commitEdit();
    List<_DestinationField> fields = _fields;
    int index = fields.indexOf(_focus);
    _focus = fields[(index + step) % fields.length];
  }

  void _cycle(int step) {
    _notice = '';
    switch (_focus) {
      case _DestinationField.location:
        int count = _destinations.length + 1;
        _switchTo((_selected + 1 + step) % count - 1);
      case _DestinationField.kind:
        _kind = _kinds[(_kinds.indexOf(_kind) + step) % _kinds.length];
        if (!_platforms.contains(_platform)) _platform = _platforms.first;
        if (_remote) _folder = _defaultFolder(_platform);
        if (_remote && _connections.isEmpty) {
          _notice = _noConnection;
        }
      case _DestinationField.machine:
        final List<String> ids = <String>[
          '',
          for (final Machine item in _machines) item.id,
        ];
        _machine =
            ids[(math.max(0, ids.indexOf(_machine)) + step) % ids.length];
      case _DestinationField.platform:
        List<String> platforms = _platforms;
        _platform =
            platforms[(platforms.indexOf(_platform) + step) % platforms.length];
        _folder = _defaultFolder(_platform);
      case _DestinationField.folder:
        _folder = _folder == 'plugins' ? 'mods' : 'plugins';
      case _DestinationField.restart:
        _restart = !_restart;
      case _DestinationField.auto:
        _auto = !_auto;
      default:
        break;
    }
  }

  void _switchTo(int index) {
    if (index == _selected) return;
    if (_dirty) {
      _pending = _DestinationPending.select;
      _pendingSelection = index;
    } else {
      _load(index);
    }
  }

  /// Opens a blank form with the name being typed, so the letters that
  /// follow New are text, not shortcuts.
  void _startNew() {
    if (_dirty) {
      _pending = _DestinationPending.create;
      return;
    }
    if (_selected >= 0) _load(-1);
    _beginEdit(_DestinationField.name);
  }

  void _back() {
    if (_dirty) {
      _pending = _DestinationPending.back;
    } else {
      _active = false;
    }
  }

  void _confirm() {
    _DestinationPending? pending = _pending;
    _pending = null;
    switch (pending) {
      case _DestinationPending.back:
        _active = false;
      case _DestinationPending.select:
        _load(_pendingSelection);
      case _DestinationPending.create:
        _load(-1);
        _beginEdit(_DestinationField.name);
      case _DestinationPending.remove:
        _finish(
          ProjectDestinationEdit(
            action: ProjectDestinationEditAction.remove,
            arguments: <String>['destination', _name, '--remove'],
          ),
        );
      case null:
        break;
    }
  }

  void _save() {
    String name = _name.trim();
    String minecraft = _minecraft.trim();
    if (!RegExp(r'^[a-z0-9][a-z0-9._-]*$').hasMatch(name)) {
      _invalid(
        _DestinationField.name,
        'Name: use lowercase letters, digits, . _ -',
      );
      return;
    }
    if (_selected < 0 &&
        _destinations.any(
          (Map<String, Object?> destination) => destination['name'] == name,
        )) {
      _invalid(_DestinationField.name, 'Name: this location already exists.');
      return;
    }
    if (_kind == 'directory' && _path.trim().isEmpty) {
      _invalid(_DestinationField.address, 'Path: enter an export directory.');
      return;
    }
    if (_kind == 'instance' && _instance.trim().isEmpty) {
      _invalid(_DestinationField.address, 'Instance: enter an instance name.');
      return;
    }
    if (_remote && _connections.isEmpty) {
      _invalid(_DestinationField.address, _noConnection);
      return;
    }
    if (_remote && _server.isEmpty) {
      _invalid(
        _DestinationField.address,
        'Server: press Enter to pick one from the panel.',
      );
      return;
    }
    bool proxy = _platform == 'velocity' || _platform == 'bungee';
    if ((_kind == 'dropins' || (_remote && !proxy) || minecraft.isNotEmpty) &&
        !RegExp(r'^\d+(?:\.\d+)*$').hasMatch(minecraft)) {
      _invalid(
        _DestinationField.minecraft,
        'Minecraft version: enter an exact value, e.g. 26.3.',
      );
      return;
    }
    _finish(
      ProjectDestinationEdit(
        action: ProjectDestinationEditAction.save,
        arguments: <String>[
          'destination',
          name,
          if (_kind == 'directory') ...<String>['--path', _path.trim()],
          if (_kind == 'instance') ...<String>['--instance', _instance.trim()],
          if (_kind == 'dropins') '--dropins',
          if (_choosesMachine && _machine.isNotEmpty) ...<String>[
            '--machine',
            _machine,
          ],
          if (_remote) ...<String>[
            '--server',
            _server,
            '--connection',
            _connection,
            '--dir',
            _folder,
            if (_restart) '--restart',
          ],
          if (_platform != 'any') ...<String>['--platform', _platform],
          if (minecraft.isNotEmpty) ...<String>['--mc', minecraft],
          // Unchanged, the saved value carries over, so only a flip is sent.
          if ('$_auto' != _baseline.last) ...<String>[
            '--auto',
            _auto ? 'on' : 'off',
          ],
        ],
      ),
    );
  }

  void _invalid(_DestinationField field, String message) {
    _focus = field;
    _notice = message;
  }

  void _finish(ProjectDestinationEdit result) {
    _result = result;
    _active = false;
  }

  Future<void> _pickDirectory() async {
    if (_kind != 'directory') return;
    _focus = _DestinationField.address;
    _terminal.restore();
    try {
      String? selected = await _directoryPicker(initialDirectory: _path);
      if (selected != null) {
        _path = selected;
        _notice = '';
      }
    } on NativeDirectoryPickerException catch (error) {
      _notice = projectText(error);
    } finally {
      _terminal.activate();
      _previousFrame = null;
    }
  }

  Future<void> _chooseServer() async {
    _focus = _DestinationField.address;
    ProjectServerPicker? pick = _pickServer;
    if (_connections.isEmpty || pick == null) {
      _notice = _noConnection;
      return;
    }
    _terminal.restore();
    try {
      ProjectRemotePick? picked = await PromptLayer.over(
        _previousFrame?.split('\n') ?? const [],
        () => pick(_connection.isEmpty ? null : _connection),
        theme: _theme,
      );
      if (picked != null) {
        _connection = picked.connection;
        _server = picked.server.identifier;
        _serverName = picked.server.name;
        _notice = '';
      }
    } catch (error) {
      _notice = 'Cannot list servers: ${projectRemoteFailure(error)}';
    } finally {
      _terminal.activate();
      _previousFrame = null;
    }
  }

  Future<void> _activate(String id) async {
    if (id == 'cancel') {
      _editing = null;
      return;
    }
    _commitEdit();
    if (_pending != null) {
      if (id == 'confirm') _confirm();
      if (id == 'keep') _pending = null;
      return;
    }
    if (id.startsWith('saved:')) {
      _switchTo(int.parse(id.substring(6)));
      return;
    }
    if (id.startsWith('field:')) {
      _DestinationField field = _DestinationField.values.byName(
        id.substring(6),
      );
      if (!_fields.contains(field)) return;
      _focus = field;
      if (<_DestinationField>{
        _DestinationField.location,
        _DestinationField.kind,
        _DestinationField.machine,
        _DestinationField.platform,
        _DestinationField.folder,
        _DestinationField.restart,
        _DestinationField.auto,
      }.contains(field)) {
        _cycle(1);
      } else if (field == _DestinationField.address && _remote) {
        await _chooseServer();
      } else {
        _beginEdit(field);
      }
      return;
    }
    switch (id) {
      case 'back':
        _back();
      case 'new':
        _startNew();
      case 'save':
        _save();
      case 'browse':
        await _pickDirectory();
      case 'remove':
        if (_selected >= 0) _pending = _DestinationPending.remove;
      case 'deliver':
        if (_deliverEnabled) {
          _finish(
            ProjectDestinationEdit(
              action: ProjectDestinationEditAction.deliver,
              destination: Map<String, Object?>.from(_destinations[_selected]),
            ),
          );
        } else {
          _notice = !_canDeliver
              ? 'Nothing is built yet. Build something first.'
              : 'Save this destination before delivering to it.';
        }
    }
  }

  String? _hit(TermEvent event) {
    for (ButtonSpan span in _hits[event.row - 1] ?? <ButtonSpan>[]) {
      if (event.col - 1 >= span.colStart && event.col - 1 < span.colEnd) {
        return span.id;
      }
    }
    return null;
  }

  Future<void> _handle(TermEvent event) async {
    if (event.kind == TermEventKind.mouseMove) {
      _hovered = _hit(event);
      return;
    }
    if (event.kind == TermEventKind.mouseDown) {
      _pressed = event.button == 0 ? _hit(event) : null;
      return;
    }
    if (event.kind == TermEventKind.mouseUp) {
      String? pressed = _pressed;
      _pressed = null;
      if (event.button == 0 && pressed != null && pressed == _hit(event)) {
        await _activate(pressed);
      }
      return;
    }
    _hovered = null;
    if (event.kind == TermEventKind.ctrlC) {
      _active = false;
      return;
    }
    if (_pending != null) {
      if (event.kind == TermEventKind.enter ||
          (event.kind == TermEventKind.char && event.char == 'y')) {
        _confirm();
      }
      if (event.kind == TermEventKind.escape ||
          (event.kind == TermEventKind.char && event.char == 'n')) {
        _pending = null;
      }
      return;
    }
    if (_editing != null) {
      _handleEdit(event);
      return;
    }
    switch (event.kind) {
      case TermEventKind.escape:
        _back();
      case TermEventKind.tab:
      case TermEventKind.arrowDown:
      case TermEventKind.wheelDown:
        _moveFocus(1);
      case TermEventKind.arrowUp:
      case TermEventKind.wheelUp:
        _moveFocus(-1);
      case TermEventKind.arrowLeft:
        _cycle(-1);
      case TermEventKind.arrowRight:
        _cycle(1);
      case TermEventKind.enter:
        await _activate('field:${_focus.name}');
      case TermEventKind.home:
        _focus = _fields.first;
      case TermEventKind.end:
        _focus = _fields.last;
      case TermEventKind.char:
        String? action = switch (event.char) {
          'a' => 'new',
          's' => 'save',
          'r' => 'remove',
          'd' => 'deliver',
          'q' => 'back',
          'f' => 'browse',
          ' ' => 'field:${_focus.name}',
          _ => null,
        };
        if (action != null) await _activate(action);
      default:
        break;
    }
  }

  void _handleEdit(TermEvent event) {
    switch (event.kind) {
      case TermEventKind.escape:
        _editing = null;
      case TermEventKind.enter:
        _commitEdit();
      case TermEventKind.tab:
      case TermEventKind.arrowDown:
        _moveFocus(1);
      case TermEventKind.arrowUp:
        _moveFocus(-1);
      case TermEventKind.arrowLeft:
        _cursor = math.max(0, _cursor - 1);
      case TermEventKind.arrowRight:
        _cursor = math.min(_editRunes.length, _cursor + 1);
      case TermEventKind.home:
        _cursor = 0;
      case TermEventKind.end:
        _cursor = _editRunes.length;
      case TermEventKind.backspace:
        if (_cursor > 0) _editRunes.removeAt(--_cursor);
      case TermEventKind.delete:
        if (_cursor < _editRunes.length) _editRunes.removeAt(_cursor);
      case TermEventKind.char:
        List<int> added = projectText(event.char).runes.toList();
        _editRunes.insertAll(_cursor, added);
        _cursor += added.length;
      default:
        break;
    }
  }

  String _fit(String value, int width) => Ansi.padVisible(
    Ansi.clipVisible(value, math.max(0, width)),
    math.max(0, width),
  );

  String _editView(int width) {
    String before = projectText(String.fromCharCodes(_editRunes.take(_cursor)));
    int start = 0;
    while (before.length > width - 3 && start < _cursor) {
      start++;
      before = projectText(
        String.fromCharCodes(_editRunes.sublist(start, _cursor)),
      );
    }
    StringBuffer value = StringBuffer('${start > 0 ? '<' : ''}$before|');
    for (int rune in _editRunes.skip(_cursor)) {
      String character = projectText(String.fromCharCode(rune));
      if (value.length + character.length > width) break;
      value.write(character);
    }
    return _fit(value.toString(), width);
  }

  /// Opens the folder picker from the Path row.
  ButtonSpec _browse(int width) => ButtonSpec(
    id: 'browse',
    label: 'Browse',
    shortcut: width < 64 ? null : 'f',
  );

  String _fieldLine(_DestinationField field, int width) {
    String label = switch (field) {
      _DestinationField.name => 'Name',
      _DestinationField.kind => 'Kind',
      _DestinationField.machine => 'Machine',
      _DestinationField.address => switch (_kind) {
        'instance' => 'Instance',
        'dropins' => 'Dropins',
        'remote' => 'Server',
        _ => 'Path',
      },
      _DestinationField.platform => 'Platform',
      _DestinationField.minecraft => 'Minecraft version',
      _DestinationField.folder => 'Folder',
      _DestinationField.restart => 'Restart after',
      _DestinationField.auto => 'Auto deliver',
      _DestinationField.location => 'Location',
    };
    final ButtonSpec? browse =
        field == _DestinationField.address && _kind == 'directory'
        ? _browse(_terminal.columns)
        : null;
    int valueWidth =
        width - 20 - (browse == null ? 0 : chipWidth(browse, _theme) + 1);
    String value;
    if (_editing == field) {
      value = _editView(valueWidth);
    } else {
      value = switch (field) {
        _DestinationField.name => _name.isEmpty ? '(required)' : _name,
        _DestinationField.kind =>
          '< ${switch (_kind) {
            'instance' => 'Instance',
            'dropins' => 'Dropins',
            'remote' => 'Remote server',
            _ => 'Directory',
          }} >',
        _DestinationField.address =>
          _kind == 'dropins'
              ? 'Managed by Multiplexor'
              : _remote
              ? _server.isNotEmpty
                    ? '$_serverName ($_server) on $_connectionName'
                    : _connections.isEmpty
                    ? 'No Remote connection'
                    : 'Enter: pick from the panel'
              : _value(field).isEmpty
              ? '(required)'
              : _value(field),
        _DestinationField.machine =>
          '< ${_machine.isEmpty ? thisMachineName : Machine.nameOf(_machines, _machine)} >',
        _DestinationField.platform => '< $_platform >',
        _DestinationField.minecraft =>
          _minecraft.isNotEmpty
              ? _minecraft
              : _kind == 'dropins' || _remote
              ? 'Required, e.g. 26.3'
              : _kind == 'instance'
              ? 'Use instance version'
              : 'Any version (optional)',
        _DestinationField.folder => '< $_folder >',
        _DestinationField.restart => _switch(_restart),
        _DestinationField.auto => _switch(_auto),
        _DestinationField.location => '',
      };
      if (field == _DestinationField.name && _selected >= 0) {
        value = '$value (fixed)';
      }
      value = _fit(projectText(value), valueWidth);
    }
    String line = '${_focus == field ? '>' : ' '} ${label.padRight(17)} $value';
    final String styled = _focus == field
        ? _theme.paint(line, '${_theme.bold}${_theme.accent}')
        : _hovered == 'field:${field.name}'
        ? _theme.paint(line, '${_theme.bold}${_theme.textStrong}')
        : line;
    return browse == null
        ? styled
        : '$styled ${renderChip(browse, _theme, state: buttonStateFor(browse, _hovered, _pressed))}';
  }

  String _switch(bool on) =>
      '${on ? _theme.glyphs.bulletOn : _theme.glyphs.bulletOff} '
      '${on ? 'On' : 'Off'}';

  void _render() {
    int width = math.max(1, _terminal.columns);
    int height = math.max(1, _terminal.lines);
    _hits.clear();
    // The same gutters as the dashboard: text at [inset], and sections with
    // two columns of their own at [margin].
    final int inset = width < 48
        ? 0
        : width < 104
        ? 2
        : 3;
    final int margin = math.max(0, inset - 2);
    final int body = width - 2 * margin;
    final int room = width - 2 * inset;
    final String gutter = ' ' * inset;
    List<String> lines = <String>[
      '$gutter${_theme.paint('MULTIPLEXOR', '${_theme.bold}${_theme.accent}')}'
          '  ${_theme.paint('Destinations', '${_theme.bold}${_theme.textStrong}')}',
    ];
    void addChips(ButtonRowRender chips) {
      _hits[lines.length] = shiftSpans(chips.spans, inset);
      lines.add('$gutter${chips.row}');
    }

    ButtonRowRender chipRow(List<ButtonSpec> buttons) => layoutChips(
      buttons: buttons,
      width: room,
      theme: _theme,
      hoveredId: _hovered,
      pressedId: _pressed,
    );
    if (width < 48 || height < 14) {
      lines.add('Needs 48 columns and 14 rows.');
      addChips(
        chipRow(const <ButtonSpec>[
          ButtonSpec(id: 'back', label: 'Back', shortcut: 'q'),
        ]),
      );
    } else {
      bool lateral = width >= 96;
      String location = _selected < 0
          ? 'New location'
          : '${_selected + 1}/${_destinations.length}  $_name';
      final bool located = _focus == _DestinationField.location;
      lines.add(
        '${gutter.substring(2)}${_theme.paint('${located ? '>' : ' '} Location  < $location >${_dirty ? '  unsaved' : ''}', located
            ? _theme.accent
            : _hovered == 'field:location'
            ? _theme.textStrong
            : _theme.muted)}',
      );
      _hits[1] = <ButtonSpan>[
        ButtonSpan(id: 'field:location', colStart: 0, colEnd: width),
      ];
      int savedWidth = lateral ? math.min(32, (width * 0.28).floor()) : 0;
      int formOffset = lateral ? savedWidth + 1 : 0;
      int formWidth = body - formOffset;
      List<_DestinationField> formFields = _formFields;
      final spacious = height >= 20 && _theme.panel.isNotEmpty;
      final stride = spacious
          ? ((height - 9) ~/ formFields.length).clamp(1, 3)
          : 1;
      final fields = <String>[];
      for (final field in formFields) {
        for (int i = 0; i < stride; i++) {
          final line = i == (stride - 1) ~/ 2
              ? _fieldLine(field, formWidth - 4)
              : '';
          fields.add(
            _focus == field
                ? _theme.surface(_fit(line, formWidth - 4), _theme.selectionBar)
                : line,
          );
        }
      }
      List<String> form = renderSection(
        title: _selected < 0 ? 'NEW LOCATION' : 'EDIT LOCATION',
        badge: _dirty ? 'unsaved' : null,
        content: fields,
        width: formWidth,
        theme: _theme,
        emphasis: PanelEmphasis.active,
      );
      for (int index = 0; index < formFields.length; index++) {
        _DestinationField field = formFields[index];
        if (!_fields.contains(field)) continue;
        final int end = margin + formOffset + formWidth - 2;
        final int browse =
            field == _DestinationField.address && _kind == 'directory'
            ? chipWidth(_browse(width), _theme)
            : 0;
        final spans = <ButtonSpan>[
          ButtonSpan(
            id: 'field:${field.name}',
            colStart: margin + formOffset + 2,
            colEnd: browse == 0 ? end : end - browse - 1,
          ),
          if (browse > 0)
            ButtonSpan(id: 'browse', colStart: end - browse, colEnd: end),
        ];
        for (int i = 0; i < stride; i++) {
          _hits[index * stride + 3 + i] = List.of(spans);
        }
      }
      if (lateral) {
        final savedStride = _destinations.length * stride <= fields.length
            ? stride
            : 1;
        int capacity = math.min(
          math.max(1, (height - 9) ~/ savedStride),
          math.max(5, _destinations.length),
        );
        int start = math.max(0, _selected - capacity + 1);
        List<String> saved = <String>[];
        for (
          int index = start;
          index < math.min(_destinations.length, start + capacity);
          index++
        ) {
          String name = projectText(_destinations[index]['name']);
          final label = _theme.paint(
            '${index == _selected ? '>' : ' '} $name',
            index == _selected
                ? _theme.accent
                : _hovered == 'saved:$index'
                ? '${_theme.bold}${_theme.textStrong}'
                : _theme.text,
          );
          for (int i = 0; i < savedStride; i++) {
            final line = i == (savedStride - 1) ~/ 2 ? label : '';
            saved.add(
              index == _selected
                  ? _theme.surface(
                      _fit(line, savedWidth - 4),
                      _theme.selectionBar,
                    )
                  : line,
            );
            _hits
                .putIfAbsent(saved.length + 2, () => <ButtonSpan>[])
                .add(
                  ButtonSpan(
                    id: 'saved:$index',
                    colStart: margin + 2,
                    colEnd: margin + savedWidth - 2,
                  ),
                );
          }
        }
        if (saved.isEmpty) saved.add('No saved locations.');
        while (saved.length < math.max(5, fields.length)) {
          saved.add('');
        }
        List<String> savedPanel = renderSection(
          shaded: true,
          title: 'SAVED / ${_destinations.length}',
          content: saved,
          width: savedWidth,
          theme: _theme,
        );
        for (
          int index = 0;
          index < math.max(savedPanel.length, form.length);
          index++
        ) {
          lines.add(
            '${' ' * margin}${index < savedPanel.length ? savedPanel[index] : ' ' * savedWidth} '
            '${index < form.length ? form[index] : ' ' * formWidth}',
          );
        }
      } else {
        lines.addAll(form.map((String line) => '${' ' * margin}$line'));
      }
      if (spacious) {
        while (lines.length < height - 4) {
          lines.add('');
        }
      }
      String message = _pending == _DestinationPending.remove
          ? 'Remove $_name? Its files are kept.'
          : _pending != null
          ? 'Discard unsaved changes?'
          : _notice.isNotEmpty
          ? _notice
          : '';
      lines.add(
        gutter +
            _theme.paint(
              message,
              _pending != null
                  ? _theme.warn
                  : _notice.isNotEmpty
                  ? _theme.danger
                  : _theme.muted,
            ),
      );
      List<ButtonSpec> buttons = _pending != null
          ? <ButtonSpec>[
              ButtonSpec(
                id: 'confirm',
                label: _pending == _DestinationPending.remove
                    ? 'Remove'
                    : 'Discard',
                shortcut: 'y',
                danger: true,
              ),
              const ButtonSpec(
                id: 'keep',
                label: 'Keep editing',
                shortcut: 'n',
              ),
            ]
          : <ButtonSpec>[
              const ButtonSpec(id: 'back', label: 'Back', shortcut: 'q'),
              const ButtonSpec(id: 'new', label: 'New', shortcut: 'a'),
              const ButtonSpec(id: 'save', label: 'Save', shortcut: 's'),
              ButtonSpec(
                id: 'remove',
                label: 'Remove',
                shortcut: 'r',
                enabled: _selected >= 0,
                danger: true,
              ),
              ButtonSpec(
                id: 'deliver',
                label: 'Deliver',
                shortcut: 'd',
                enabled: _deliverEnabled,
              ),
            ];
      addChips(
        layoutChips(
          primaryId: _pending == null ? 'save' : 'confirm',
          buttons: buttons,
          width: room,
          theme: _theme,
          showShortcuts: width >= 64,
          hoveredId: _hovered,
          pressedId: _pressed,
        ),
      );
      if (lines.length < height && _editing != null) {
        addChips(
          chipRow(const <ButtonSpec>[
            ButtonSpec(id: 'accept', label: 'Accept', shortcut: 'Enter'),
            ButtonSpec(id: 'cancel', label: 'Cancel', shortcut: 'Esc'),
          ]),
        );
      }
    }
    while (lines.length < height) {
      lines.add('');
    }
    final rows = lines
        .take(height)
        .map((String line) => _theme.surface(_fit(line, width), _theme.canvas))
        .toList(growable: false);
    final tick =
        _motion.elapsedMilliseconds ~/ NebulaLayer.interval.inMilliseconds;
    final next =
        (space?.active(_theme) ?? false
                ? NebulaLayer(rows, width, _theme, space: space).rowsAt(tick)
                : rows)
            .join('\n');
    String patch = renderTerminalPatch(
      previous: _previousFrame,
      next: next,
      forceFull: width != _lastWidth || height != _lastHeight,
    );
    _terminal.write(synchronizeTerminalPatch(patch.replaceAll('\n', '\r\n')));
    _previousFrame = next;
    _lastWidth = width;
    _lastHeight = height;
  }
}
