/// The full-screen monitoring dashboard's event loop.
///
/// Everything that can be pure lives elsewhere — key bindings in
/// `monitor_keymap.dart`, frame layout in `monitor_model.dart`,
/// `monitor_detail_model.dart` and their shared `monitor_frame_util.dart`,
/// sampling in `metrics_sampler.dart`, loop cadence in `monitor_cadence.dart`.
/// What is left here is the part that cannot be: owning the terminal
/// (alternate screen, raw mode, mouse reporting), driving a 250 ms
/// heartbeat, and handing the terminal back to legacy flows and reclaiming
/// it afterwards.
library;

import 'dart:async';
import 'dart:io';

import '../../utils/prompt/flow_notice.dart';
import '../../utils/prompt/prompt_layer.dart';
import '../../utils/terminal/clipboard.dart';
import '../../utils/terminal/command_palette.dart';
import '../../utils/terminal/frame_patch.dart';
import '../../utils/terminal/popup_menu.dart';
import '../../utils/terminal/space.dart';
import '../../utils/terminal/term_events.dart';
import '../../utils/terminal/term_io.dart';
import '../../utils/terminal/theme.dart';
import '../app_header.dart';
import '../instance_bulk.dart';
import '../machines/machine.dart' show localMachine;
import '../projects/project_process.dart' show projectErrorText;
import '../runtime_state.dart';
import '../space_menu.dart';
import 'console_log.dart';
import 'console_view.dart';
import 'metric_sample.dart';
import 'metrics_sampler.dart';
import 'monitor_activity.dart';
import 'monitor_cadence.dart';
import 'monitor_confirm.dart';
import 'monitor_console_pane.dart';
import 'monitor_detail_model.dart';
import 'monitor_frame_util.dart';
import 'monitor_hitbox.dart';
import 'monitor_keymap.dart';
import 'monitor_layout.dart';
import 'monitor_list_view.dart';
import 'monitor_menus.dart';
import 'monitor_modal.dart';
import 'monitor_model.dart';
import 'monitor_space.dart';
import 'monitor_operations.dart';
import 'monitor_prompt.dart';
import 'monitor_prompt_row.dart';
import 'monitor_selection.dart';
import 'monitor_slash.dart';
import 'monitor_update.dart';
import 'new_server_dialog.dart';
import 'server_console.dart';

part 'monitor_screen_actions.dart';
part 'monitor_screen_commands.dart';
part 'monitor_screen_input.dart';
part 'monitor_screen_menus.dart';

/// How long each iteration waits for input: the heartbeat that notices
/// resizes, the clock and the sweep cadence. Input arriving, or a sweep or
/// log read finishing, ends the wait early.
const Duration _readTimeout = Duration(milliseconds: 240);

/// Where input cannot be read off-isolate (see [TermIo.startInputPump]),
/// each iteration blocks in a synchronous read and then hands this slice
/// back to the VM's event loop. It has to be non-zero: a zero-duration
/// delay resumes this loop at the head of the event queue, which advances a
/// pending async chain by only one step per tick.
const Duration _yieldWindow = Duration(milliseconds: 10);

/// How often metrics are swept, measured on the wall clock rather than in
/// iterations: held keys and trackpad scrolling produce iterations, and
/// neither should turn into a sweep storm.
const Duration _localSweepInterval = Duration(seconds: 2);

/// A new terminal geometry must persist this long before the monitor rebuilds
/// around it. Some terminal hosts briefly report a tiny intermediate size
/// while updating their own layout; accepting that one reading produces a
/// resize-required card followed immediately by another full repaint.
const Duration monitorGeometrySettleTime = Duration(milliseconds: 500);

typedef MonitorGeometry = ({int columns, int lines});

/// Filters transient terminal-size readings while accepting the first real
/// size immediately.
///
/// A changed geometry returns `null` until it remains unchanged for
/// [settleTime]. Callers should skip that render rather than draw either the
/// old frame into a smaller terminal or a temporary small layout. Returning
/// to the accepted geometry cancels the candidate immediately.
class MonitorGeometryStabilizer {
  MonitorGeometryStabilizer({this.settleTime = monitorGeometrySettleTime});

  final Duration settleTime;

  MonitorGeometry? _accepted;
  MonitorGeometry? _candidate;
  DateTime? _candidateSince;

  MonitorGeometry? observe({
    required int columns,
    required int lines,
    required DateTime now,
  }) {
    final MonitorGeometry observed = (columns: columns, lines: lines);
    final MonitorGeometry? accepted = _accepted;
    if (accepted == null) {
      _accepted = observed;
      return observed;
    }
    if (observed == accepted) {
      _candidate = null;
      _candidateSince = null;
      return accepted;
    }
    if (observed != _candidate) {
      _candidate = observed;
      _candidateSince = now;
      return null;
    }
    final DateTime since = _candidateSince ?? now;
    if (now.difference(since) < settleTime) {
      return null;
    }
    _accepted = observed;
    _candidate = null;
    _candidateSince = null;
    return observed;
  }

  void reset() {
    _accepted = null;
    _candidate = null;
    _candidateSince = null;
  }
}

/// Advances the chart clock only when a newer telemetry sample exists.
/// Re-render heartbeats therefore cannot slide and rebucket otherwise
/// unchanged charts between provider sweeps.
DateTime monitorDataTime({
  required DateTime previous,
  required Iterable<MetricSample?> latestSamples,
}) {
  DateTime newest = previous;
  for (final MetricSample? sample in latestSamples) {
    if (sample != null && sample.ts.isAfter(newest)) {
      newest = sample.ts;
    }
  }
  return newest;
}

/// How long a finished flow's notice stays in the footer.
const Duration _noticeLifetime = Duration(seconds: 8);

/// The longest leaving the dashboard waits on a sweep still in flight.
const Duration _settleLimit = Duration(seconds: 2);

/// Output rows one wheel step moves.
const int _wheelRows = 3;

/// The longest a burst of keys or wheel steps goes undrawn.
const Duration _burstLimit = Duration(milliseconds: 60);

/// Enter the alternate screen buffer and hide the cursor.
const String _enterAltScreen = '\x1B[?1049h\x1B[?25l';

/// Leave the alternate screen buffer and show the cursor.
const String _leaveAltScreen = '\x1B[?1049l\x1B[?25h';

/// The prefix [renderTerminalPatch] puts on a full-frame repaint. A patch
/// that starts with it carries `\n`-separated rows and needs carriage
/// returns added before it can be written in raw mode.
const String _fullFramePrefix = '\x1B[H\x1B[2J';

/// Why the monitor screen stopped: either the user left it, or it is
/// handing off to a flow the dashboard itself does not implement.
///
/// There is exactly one of the latter left. Every other hand-off the
/// dashboard used to report — opening an instance, creating one, the build
/// menu — is now a modal card and an injected callback run on a suspended
/// terminal, so the session is never torn down for it. A consumer switch
/// stays a result because it invalidates the sampler and its trend store:
/// the caller has to build a new session, not resume this one.
sealed class MonitorResult {
  const MonitorResult();
}

/// The user quit the dashboard.
class MonitorQuit extends MonitorResult {
  const MonitorQuit();
}

/// The user asked to switch consumer profiles.
class MonitorSwitchConsumer extends MonitorResult {
  const MonitorSwitchConsumer();
}

/// The user moved between the Local and Remote tabs.
class MonitorSwitchView extends MonitorResult {
  const MonitorSwitchView();
}

class MonitorUpdateRequested extends MonitorResult {
  const MonitorUpdateRequested();
}

/// Runs the command-center dashboard until the user leaves it.
///
/// Every collaborator is injected: [sampler] supplies metric history,
/// [loadSnapshot] rebuilds the workspace view after each sweep, [openConsole]
/// finds a server's output and [sendCommand] types into it. [runCommand] and
/// [bulkAction] run while the dashboard keeps the terminal;
/// [instanceAction], [workspaceAction] and [attachConsoles] may prompt or
/// take the terminal over.
///
/// [suspend] receives a flow to run and is only responsible for running it:
/// the screen brackets the call with its own terminal transitions (leaving
/// the alternate screen and raw mode before, reclaiming both after), so no
/// injected callback can leave the terminal in a half-owned state.
class MonitorScreen {
  MonitorScreen({
    required this.sampler,
    required MonitorTheme theme,
    required this.loadSnapshot,
    required this.suspend,
    required this.runCommand,
    required this.operations,
    this.otherOperationsBusy,
    required this.instanceAction,
    required this.workspaceAction,
    required this.bulkAction,
    required this.sendCommand,
    ServerConsole? Function(String instance)? openConsole,
    this.attachConsoles,
    this.newServerDialog,
    this.machineAction,
    this.resumeBuilds,
    Duration sweepInterval = _localSweepInterval,
    this.sweepIntervalProvider,
    this.refreshImmediately = true,
    this.sessionInvalidated,
    this.update,
    MonitorLayout? layout,
    Clipboard? clipboard,
    String? initialInstance,
  }) : _theme = theme,
       _layout = layout ?? MonitorLayout(),
       _clipboard = clipboard ?? Clipboard(),
       _consoles = MonitorConsoles(openConsole ?? (String _) => null),
       _sweepInterval = sweepInterval,
       _initialInstance = initialInstance;

  /// Opens the card on [place], a machine ID, and [type].
  final NewServerDialog Function(
    void Function() redraw, {
    String? place,
    String? type,
  })?
  newServerDialog;

  /// Runs [action] on the machine with this ID; adding one has none. Null
  /// where machines cannot be added.
  final Future<void> Function(MachineAction action, String machine)?
  machineAction;
  NewServerDialog? _newServer;
  final MonitorMetricsSource sampler;
  final MonitorOperations operations;
  final bool Function()? otherOperationsBusy;
  final Future<String> Function(String instance, MonitorCommand command)
  runCommand;
  // Keep progress visible until a sweep started after completion has returned.
  final _finishing = <String, String>{};
  Map<String, RuntimeState> _states = const <String, RuntimeState>{};
  bool _pending(String id) =>
      _finishing.containsKey(id) || operations.contains(id);
  bool get _working => operations.busy || otherOperationsBusy?.call() == true;

  void _showNotice(String message) {
    _notice = message;
    _noticeUntil = DateTime.now().add(_noticeLifetime);
    _markDirty();
  }

  /// Shows what an action did and keeps it in the activity list. A failure
  /// stays on screen over the successes that follow it.
  void _report(String message) {
    const String prefix = 'Failed · ';
    final bool failed = message.startsWith(prefix);
    _layout.activity.add(
      failed ? message.substring(prefix.length) : message,
      failed: failed,
    );
    if (failed) {
      _layout.space.signal(SpaceSignal.failed);
      return _showNotice('$message · e details');
    }
    if (_notice?.startsWith(prefix) == true &&
        DateTime.now().isBefore(_noticeUntil)) {
      return;
    }
    _showNotice(message);
  }

  void _commandFinished(Map<String, String> finished) {
    _finishing.addAll(finished);
    _markDirty();
    _kickRefresh(queue: true);
  }

  final MonitorLayout _layout;
  final Future<String?> Function()? resumeBuilds;
  final MonitorUpdate? update;
  final MonitorTheme _theme;
  MonitorTheme get theme => _layout.space.themed(_theme);
  final Future<MonitorSnapshot> Function() loadSnapshot;
  final Future<void> Function(Future<void> Function() flow) suspend;
  final Future<void> Function(String instance, InstanceModalAction action)
  instanceAction;

  /// Runs [action] on a suspended terminal and says which tab the owner left
  /// from, null when the flow has none.
  final Future<AppTab?> Function(
    WorkspaceModalAction action,
    String? selectedInstance,
  )
  workspaceAction;

  /// Opens the terminals of every running server beside [instance]; null
  /// where the provider has none.
  final Future<void> Function(String? instance)? attachConsoles;

  /// Types [command] into a server. Completes once it was handed over.
  final Future<void> Function(String instance, String command) sendCommand;

  /// Runs [action] on [instances]: in the background, or on a suspended
  /// terminal where [monitorBulkPrompts] says it asks first.
  final Future<void> Function(
    List<String> instances,
    InstanceBulkAction action,
    MonitorSnapshot snapshot,
  )
  bulkAction;

  final Duration _sweepInterval;

  /// Optional live cadence source. It is evaluated on every heartbeat so a
  /// provider can adapt after its fleet size changes without rebuilding the
  /// screen. When absent, [sweepInterval] remains the constructor's static
  /// value (two seconds by default).
  final Duration Function()? sweepIntervalProvider;

  /// The refresh cadence currently in force.
  Duration get sweepInterval => sweepIntervalProvider?.call() ?? _sweepInterval;

  /// Whether entering the loop should immediately sweep. Callers that
  /// preload metrics can disable this and begin the normal cadence now.
  final bool refreshImmediately;

  /// Reports that a suspended flow changed the backing provider session and
  /// this screen must be rebuilt with a new sampler/store.
  final bool Function()? sessionInvalidated;

  /// Selected on the first frame when present, then forgotten.
  String? _initialInstance;

  /// Every server the provider has.
  MonitorSnapshot _fleet = const MonitorSnapshot(
    instances: <String>[],
    history: <String, List<MetricSample>>{},
    consumerName: '',
  );

  /// [_fleet] as the list shows it: filtered and sorted.
  late MonitorSnapshot _snapshot = _fleet;
  MonitorListView get _list => _layout.list(_fleet.view);

  /// The frame text last written, i.e. what the terminal is showing. Null
  /// means "nothing trustworthy on screen": the next render is a full one.
  String? _last;
  List<String> _workspaceRows = const [];
  NebulaFrame? _nebula;
  final _motion = Stopwatch();
  int _lastTick = 0;

  /// The hitboxes from the most recently built frame — the mouse-click map.
  /// Rebuilt every [_render], including in detail mode, where it is always
  /// empty (the detail view has no clickable regions yet), and while a modal
  /// is open, where it is the modal's own three layers and nothing else.
  List<MonitorHitbox> _hitboxes = const <MonitorHitbox>[];

  /// The dashboard's own regions, also while something covers it.
  List<MonitorHitbox> _controls = const <MonitorHitbox>[];

  /// The id of the region the pointer is currently over, and the id the
  /// pointer went down on and has not been released over yet. Both name a
  /// hitbox from the frame on screen; either is cleared the moment the id it
  /// names stops being part of that frame (see [_liveId]).
  String? _hoveredId;
  String? _pressedId;

  /// The terminal reports motion without a button, so what is under the
  /// pointer stays known after a click.
  bool _hovers = false;

  /// The server card on screen, or null when there is none. While it is
  /// non-null it owns pointer and keyboard input outright: nothing behind it
  /// is clickable and global bindings cannot leak through the card.
  InstanceModal? _modal;

  /// The open dropdown or context menu, the control it dropped from and the
  /// server it is about.
  PopupMenu? _popup;
  String? _popupFrom;
  String? _popupTarget;
  List<PopupItem> Function() _popupItems = () => const <PopupItem>[];
  CommandPalette? _palette;
  String? _paletteTarget;
  MonitorConfirm? _confirm;

  // --- console and prompt ---------------------------------------------------

  final MonitorConsoles _consoles;
  final MonitorPrompt _prompt = MonitorPrompt();
  final Clipboard _clipboard;

  /// Typing goes to the console. The prompt is open for as long as it does.
  bool _consoleFocused = false;
  bool _zoomed = false;

  /// The console region the pointer went down on, and the row it did.
  String? _dragId;
  int _dragRow = 0;
  bool _dragged = false;

  /// The enabled modal button carrying keyboard focus. Null means the first
  /// enabled button, which lets a newly opened card render focus immediately
  /// before its hitboxes have been published.
  String? _modalSelectedId;
  List<MonitorHitbox> _modalKeyboardGrid = const [];

  int _selectedIndex = 0;
  final MonitorSelection _selection = MonitorSelection();
  bool _forceFull = true;
  int _incrementalCharactersSinceFullFrame = 0;
  final Stopwatch _fullFrameAge = Stopwatch()..start();
  int _lastColumns = -1;
  int _lastLines = -1;
  final MonitorGeometryStabilizer _geometry = MonitorGeometryStabilizer();

  /// The wall clock represented by the telemetry currently on screen. It
  /// changes only when a sweep publishes a newer sample, keeping chart
  /// buckets stable between real data updates.
  DateTime _dataTime = DateTime.now().toUtc();

  /// The instance list [_selectedIndex] was last placed against; a provider
  /// outage leaves it alone so focus can find its server again.
  List<String> _focusBasis = const <String>[];

  final MonitorRedrawGate _redraw = MonitorRedrawGate();

  /// Completed to end the loop's input wait early once something on screen
  /// changed; null while the loop is not waiting.
  Completer<void>? _wake;

  /// True while input comes from [TermIo.startInputPump] rather than a
  /// blocking read.
  bool _pumped = false;

  /// When a sweep was last asked for — the wall clock the sweep cadence is
  /// paced against.
  DateTime _lastSweepKick = DateTime.fromMillisecondsSinceEpoch(0);

  /// The outcome the last suspended flow reported, shown in the footer until
  /// [_noticeUntil].
  String? _notice;
  DateTime _noticeUntil = DateTime.fromMillisecondsSinceEpoch(0);

  bool _detailMode = false;
  String _detailInstance = '';
  final Stopwatch _undrawn = Stopwatch();

  /// One sweep-and-reload at a time, so overlapping refreshes cannot
  /// interleave and publish an older snapshot over a newer one.
  late final MonitorRefresher _refresher = MonitorRefresher(_sweepAndReload);

  /// Takes over the terminal, runs the dashboard, and gives the terminal
  /// back — on every path out, including a thrown flow.
  ///
  /// Throws a [StateError] when there is no terminal to take over; callers
  /// are expected to check [TermIo.hasTerminal] and pick a non-interactive
  /// path instead.
  Future<MonitorResult> run() async {
    final TermIo io = TermIo.instance;
    if (!io.hasTerminal) {
      throw StateError(
        'The monitor dashboard requires an interactive terminal.',
      );
    }

    // Loaded before the alternate screen opens: the first frame the user
    // sees is a real one, not an empty dashboard that fills in a tick later.
    _applySnapshot(await loadSnapshot());
    final String? initial = _initialInstance;
    _initialInstance = null;
    if (initial != null) _focusServer(initial);
    _resetViewState();
    _prompt
      ..history = _layout.history
      ..suggest = _suggestions;
    operations.onComplete = _commandFinished;
    operations.onChange = _markDirty;

    try {
      // Inside the try: taking the terminal is itself a sequence of writes
      // and mode changes, and one of them throwing must still leave the
      // restore path to run.
      await _takeTerminal(io);
      return await _loop(io);
    } finally {
      operations.onComplete = null;
      operations.onChange = null;
      _finishing.clear();
      _consoles.rest();
      _layout.save();
      // restoreTerminal() is the backstop for the whole session (echo, line
      // mode, SGR, the signal watch), so a failure while stepping off the
      // alternate screen must not be allowed to skip it. A sweep still in
      // flight is not waited for: leaving must not take as long as a slow
      // capture. The owner calls [settle] before disposing what it uses.
      try {
        await _releaseTerminal(io);
      } finally {
        io.restoreTerminal();
      }
    }
  }

  /// Waits, briefly, for a sweep still in flight. Its RCON queries ride the
  /// owner's connection pools, so the owner calls this before disposing them.
  Future<void> settle() => _refresher.whenIdle(_settleLimit);

  /// Clears per-run view state so a screen re-entered after a suspended
  /// flow (new instance, build menu, consumer switch) comes back on the
  /// main view with nothing stale on it. The chart range and selection
  /// survive on purpose — they are the user's place in the dashboard.
  void _resetViewState() {
    _nebula = null;
    _motion.stop();
    _last = null;
    _forceFull = true;
    _incrementalCharactersSinceFullFrame = 0;
    _lastColumns = -1;
    _lastLines = -1;
    _geometry.reset();
    _detailMode = false;
    _detailInstance = '';
    _leaveConsole();
    _confirm = null;
    _newServer = null;
    _palette = null;
    _modal = null;
    _modalSelectedId = null;
    _closeMenu();
    _clearPointer();
    _dataTime = _latestDataTime(_dataTime);
    _clampSelection();
    _redraw.markDirty();
  }

  /// Forgets where the pointer was. Called whenever what is on screen stops
  /// being what the pointer was last measured against — a modal opening or
  /// closing, a suspension, a resize — so no chip is left lit under a
  /// pointer that is no longer over it.
  void _clearPointer() {
    _hoveredId = null;
    _pressedId = null;
    _dragId = null;
  }

  void _enterScreen(TermIo io) {
    // Re-armed on every entry, not once per run: the legacy flows a
    // suspension hands the terminal to call restoreTerminal() in their own
    // cleanup, which cancels this watch. Without re-arming, the dashboard
    // would come back from its first suspension with no way to step off the
    // alternate screen on a signal. The install is `??=`-guarded, so
    // repeating it costs nothing.
    io.installSignalRestore();
    io.setRawMode(true);
    stdout.write(_enterAltScreen);
    io.altScreenActive = true;
    io.enableMouse(drag: true, hover: true);
    io.enablePaste();
    io.drainInput();
  }

  void _leaveScreen(TermIo io) {
    io.disableMouse();
    io.disablePaste();
    stdout.write(_leaveAltScreen);
    io.altScreenActive = false;
    io.setRawMode(false);
  }

  /// [_enterScreen], then input off the event loop's critical path.
  Future<void> _takeTerminal(TermIo io) async {
    _enterScreen(io);
    _pumped = await io.startInputPump();
  }

  /// The input reader stops before raw mode ends; see
  /// [TermIo.startInputPump].
  Future<void> _releaseTerminal(TermIo io) async {
    _pumped = false;
    await io.stopInputPump();
    _leaveScreen(io);
  }

  Future<MonitorResult> _loop(TermIo io) async {
    if (refreshImmediately) {
      _kickRefresh();
    } else {
      _lastSweepKick = DateTime.now();
    }
    _render(io);

    while (true) {
      TermEvent? event;
      try {
        event = await _nextEvent(io);
      } on TermInputUnavailable {
        // stdin died under us (terminal closed, session detached): there is
        // no dashboard left to drive.
        return const MonitorQuit();
      }

      if (update?.automaticReady == true &&
          !_working &&
          _modal == null &&
          _popup == null &&
          _palette == null &&
          _confirm == null &&
          !_prompt.active &&
          _newServer == null) {
        return const MonitorUpdateRequested();
      }

      if (DateTime.now().difference(_lastSweepKick) >= sweepInterval) {
        _kickRefresh();
      }

      if (event != null) {
        final Object? before = _pointed;
        final MonitorResult? result = await _handleEvent(event);
        // Most motion crosses cells of the control it is already on.
        if (event.kind != TermEventKind.mouseMove ||
            _dragId != null ||
            before != _pointed) {
          _redraw.markDirty();
        }
        _layout.save();
        if (_working &&
            (result is MonitorQuit || result is MonitorUpdateRequested)) {
          _showNotice('Server actions in progress · try again when done');
        } else if (result != null) {
          return result;
        }
      }

      // A trackpad or a held key sends steps faster than frames are drawn.
      // Clicks are never held back: they need the frame they were aimed at.
      if (event != null && io.hasInput && _repeats(event)) {
        if (!_undrawn.isRunning) _undrawn.start();
        if (_undrawn.elapsed < _burstLimit) continue;
      }
      _undrawn
        ..stop()
        ..reset();
      _consoles.show(_consoleTarget);
      _render(io);
      _consoles.poll(_markDirty);

      if (!_pumped) {
        // The read and the render are both synchronous, so an idle
        // dashboard would spin here without ever handing control back to
        // the VM: no sweep would ever complete and the SIGINT watcher would
        // never fire. This window is what lets them run.
        await Future<void>.delayed(_yieldWindow);
      }
    }
  }

  /// Everything the pointer can light by moving.
  Object? get _pointed => (
    _hoveredId,
    _popup?.selectedId,
    _popup?.depth,
    _palette?.pointed,
    _confirm?.pointed,
    _newServer?.pointed,
  );

  static bool _repeats(TermEvent event) => switch (event.kind) {
    TermEventKind.wheelUp ||
    TermEventKind.wheelDown ||
    TermEventKind.mouseMove ||
    TermEventKind.arrowUp ||
    TermEventKind.arrowDown ||
    TermEventKind.pageUp ||
    TermEventKind.pageDown ||
    TermEventKind.char => true,
    _ => false,
  };

  /// The next input event, or null once the heartbeat passes or [_wake]
  /// fires. With the input pump the wait leaves the event loop free, so
  /// captures and log reads run at full speed instead of in 10 ms slices.
  Future<TermEvent?> _nextEvent(TermIo io) async {
    final Completer<void> wake = Completer<void>();
    _wake = wake;
    try {
      final timeout = _nebula == null ? _readTimeout : NebulaFrame.interval;
      return await io.readEventAsync(timeout, wake: wake.future);
    } finally {
      _wake = null;
    }
  }

  /// Something on screen changed outside the input path: rebuild the frame,
  /// and stop waiting for input to do it.
  void _markDirty() {
    _redraw.markDirty();
    final Completer<void>? wake = _wake;
    if (wake != null && !wake.isCompleted) {
      wake.complete();
    }
  }

  // --- rendering ----------------------------------------------------------

  void _render(TermIo io) {
    if (operations.takeNotice() case final message?) _report(message);
    final DateTime wallClock = DateTime.now();
    final MonitorGeometry? geometry = _geometry.observe(
      columns: io.terminalColumns,
      lines: io.terminalLines,
      now: wallClock,
    );
    if (geometry == null) {
      return;
    }
    final int columns = geometry.columns;
    final int lines = geometry.lines;
    if (columns != _lastColumns || lines != _lastLines) {
      // A resized terminal has already scrambled what is on screen; a
      // line-by-line patch against the old geometry would only add to it.
      // The pointer's last position was measured against the old geometry
      // too, so it goes with it.
      _lastColumns = columns;
      _lastLines = lines;
      _forceFull = true;
      _closeMenu();
      _clearPointer();
    }

    // Frames are built only when something on them changed. The clock-only
    // inputs are compared here: the header minute, the notice expiring and
    // the update chip, whose check finishes on its own.
    final Object redrawKey = (
      minute:
          wallClock.millisecondsSinceEpoch ~/ Duration.millisecondsPerMinute,
      notice: wallClock.isBefore(_noticeUntil),
      updateLabel: update?.label,
      updateState: update?.state,
    );
    final tick =
        _motion.elapsedMilliseconds ~/ NebulaFrame.interval.inMilliseconds;
    if (!_forceFull &&
        _last != null &&
        !_redraw.due(now: wallClock, key: redrawKey)) {
      final idle = _nebula;
      if (idle != null && tick != _lastTick) {
        _lastTick = tick;
        _writeFrame(io, idle.textAt(tick));
      }
      return;
    }
    _redraw.built(now: wallClock, key: redrawKey);

    _clampSelection();
    _lastTick = tick;
    final int activityFrame = !_detailMode && _stacked ? tick : -1;
    final DateTime chartNow = _dataTime;
    final InstanceModal? modal = _modal;
    final PopupMenu? popup = _popup;
    // Nothing behind a card is clickable, so nothing behind one is drawn as
    // if it were: the base frame is built with no pointer at all and the
    // pointer is spent on the card instead. A menu keeps its control lit.
    final String? baseHovered = modal == null ? _hoveredId : null;
    final String? basePressed = popup != null
        ? _popupFrom
        : modal == null
        ? _pressedId
        : null;
    final pending = {..._finishing, ...operations.pending};
    final notice = wallClock.isBefore(_noticeUntil) ? _notice : null;
    final MonitorControls controls = _frameControls();
    final MonitorFrame content = _detailMode
        ? buildDetailFrame(
            instance: _detailInstance,
            pending: pending[_detailInstance],
            blocked: _snapshot.operationBlockReasonFor(_detailInstance) != null,
            away: _snapshot.reachable(_detailInstance)
                ? null
                : _snapshot.machineFor(_detailInstance)?.status,
            siblings: _snapshot.instances.length > 1,
            notice: notice,
            history: _historyFor(_detailInstance),
            controls: controls,
            frame: activityFrame,
            columns: columns,
            lines: lines,
            theme: theme,
            range: _layout.range,
            now: chartNow,
            hoveredId: baseHovered,
            pressedId: basePressed,
          )
        : _dashboard(
            controls: controls,
            columns: columns,
            lines: lines,
            frame: activityFrame,
            now: chartNow,
            clock: wallClock,
            pending: pending,
            notice: notice,
            hoveredId: baseHovered,
            pressedId: basePressed,
          );
    final base =
        content is! NebulaFrame &&
            _layout.space.active(theme) &&
            columns >= 30 &&
            lines >= 10
        ? NebulaFrame(
            NebulaLayer(
              content.rows
                  .map((row) => theme.surface(row, theme.canvas))
                  .toList(),
              columns,
              theme,
              space: _layout.space,
            ),
            hitboxes: content.hitboxes,
            tick: tick,
          )
        : content;
    _workspaceRows = base.rows;
    final palette = _palette;
    final MonitorFrame frame = palette != null
        ? MonitorFrame(
            rows: palette.render(base.rows, columns, lines, theme),
            hitboxes: const [],
          )
        : popup != null
        ? _under(popup, base, tick, columns, lines)
        : _confirm?.render(base, columns, lines, theme) ??
              _newServer?.render(base, columns, lines, theme) ??
              (modal == null ? base : _overlay(modal, base, columns, lines));
    _nebula = frame is NebulaFrame && _layout.space.animated ? frame : null;
    if (_nebula == null) {
      _motion.stop();
    } else {
      _motion.start();
    }
    _hitboxes = frame.hitboxes;
    _controls = base.hitboxes;
    _modalKeyboardGrid = frame is MonitorModalFrame
        ? frame.keyboardGrid
        : const [];
    if (modal != null) {
      final List<String> ids = _modalButtonIds();
      if (!ids.contains(_modalSelectedId)) {
        _modalSelectedId = ids.isEmpty ? null : ids.first;
      }
    } else {
      _modalSelectedId = null;
    }
    // A hovered or pressed id that this frame does not carry names a region
    // that is no longer on screen — a chip the selection's state swapped out,
    // a row a sweep dropped. Holding on to it would light whatever chip
    // inherits the id next.
    _hoveredId = _liveId(_hoveredId);
    _pressedId = _liveId(_pressedId);

    final text =
        frame is! NebulaFrame &&
            modal == null &&
            _newServer == null &&
            _confirm == null
        ? frame.rows.map((row) => theme.surface(row, theme.canvas)).join('\n')
        : frame.rows.join('\n');
    _writeFrame(io, text);
  }

  MonitorFrame _under(
    PopupMenu popup,
    MonitorFrame base,
    int tick,
    int columns,
    int lines,
  ) {
    List<String> cover(List<String> rows) =>
        popup.render(rows, columns, lines, theme);
    return base is NebulaFrame
        ? NebulaFrame(
            base.layer,
            hitboxes: base.hitboxes,
            tick: tick,
            cover: cover,
          )
        : MonitorFrame(rows: cover(base.rows), hitboxes: base.hitboxes);
  }

  /// What the frame needs besides the servers. The console is laid out only
  /// where a layout draws it.
  MonitorControls _frameControls() {
    final ServerConsole? console = _consoles.show(_consoleTarget);
    return MonitorControls(
      prompt: _prompt,
      promptLabel: _promptLabel,
      console: console == null
          ? null
          : ConsolePane(
              view: console.view,
              message: console.message,
              focused: _consoleFocused,
              zoomed: _zoomed,
              wrap: _layout.wrap,
            ),
      list: _list,
      total: _fleet.instances.length,
      stoppable: operations.canStop(_selectedInstance ?? ''),
    );
  }

  MonitorFrame _dashboard({
    required MonitorControls controls,
    required int columns,
    required int lines,
    required int frame,
    required DateTime now,
    required DateTime clock,
    required Map<String, String> pending,
    required String? notice,
    required String? hoveredId,
    required String? pressedId,
  }) {
    final bool stacked = _stacked;
    final MonitorFrame built = buildMonitorFrame(
      interactive: true,
      monitorLayout: _layout,
      controls: controls,
      snapshot: _snapshot,
      checkedInstances: _selection.checked,
      selectedIndex: _selectedIndex,
      frame: frame,
      columns: columns,
      lines: lines,
      theme: theme,
      range: _layout.range,
      now: now,
      clockNow: clock.toUtc(),
      updateLabel: update?.state == MonitorUpdateState.available
          ? update?.label
          : null,
      updateChecking: update?.state == MonitorUpdateState.checking,
      hoveredId: hoveredId,
      pressedId: pressedId,
      pending: pending,
      notice: notice,
      logLines: stacked ? null : _tailLines(controls.console?.view),
    );
    return stacked
        ? built
        : overlayPrompt(
            built,
            prompt: _prompt,
            label: controls.promptLabel,
            notice: notice,
            columns: columns,
            theme: theme,
            hoveredId: hoveredId,
          );
  }

  /// The newest lines, for a terminal too small to scroll them in.
  static List<String>? _tailLines(ConsoleView? view) {
    if (view == null) return null;
    final List<ConsoleLine> lines = view.console.lines;
    return <String>[
      for (final ConsoleLine line in lines.skip(
        lines.length < 60 ? 0 : lines.length - 60,
      ))
        line.plain,
    ];
  }

  void _writeFrame(TermIo io, String text) {
    bool fullFrame = _forceFull || _last == null;
    String patch = renderTerminalPatch(
      previous: _last,
      next: text,
      forceFull: fullFrame,
    );
    // Raw mode turns OPOST off, so a bare '\n' drops a line without
    // returning the carriage and stair-steps the frame. Only the full-frame
    // path contains newlines at all — a patch addresses each line by cursor
    // position — so that is the only one that needs them expanded.
    String normalized = patch.startsWith(_fullFramePrefix)
        ? patch.replaceAll('\n', '\r\n')
        : patch;
    String output = synchronizeTerminalPatch(normalized);
    if (!fullFrame &&
        terminalFullFrameCheckpointDue(
          charactersSinceFullFrame: _incrementalCharactersSinceFullFrame,
          nextPatchCharacters: output.length,
          elapsedSinceFullFrame: _fullFrameAge.elapsed,
        )) {
      fullFrame = true;
      patch = renderTerminalPatch(previous: _last, next: text, forceFull: true);
      normalized = patch.replaceAll('\n', '\r\n');
      output = synchronizeTerminalPatch(normalized);
    }
    _last = text;
    _forceFull = false;
    if (output.isEmpty) {
      return;
    }
    if (fullFrame) {
      io.enableMouse(drag: true, hover: true);
      io.enablePaste();
    }
    stdout.write(output);
    if (fullFrame) {
      _fullFrameAge.reset();
    }
    _incrementalCharactersSinceFullFrame = fullFrame
        ? 0
        : _incrementalCharactersSinceFullFrame + output.length;
  }

  /// Composes [modal]'s card over [base], carrying the instance's latest
  /// reading and its flags so the card can gate the actions that depend on
  /// them.
  MonitorFrame _overlay(
    InstanceModal modal,
    MonitorFrame base,
    int columns,
    int lines,
  ) {
    final String instance = modal.instance;
    final InstanceFlags flags = _snapshot.flagsFor(instance);
    return overlayModal(
      base: base,
      modal: modal,
      latest: _latestFor(instance),
      locked: flags.locked,
      isolated: flags.isolated,
      remote: _snapshot.view == MonitorView.remote,
      operationBlockReason: _snapshot.operationBlockReasonFor(instance),
      machine: _snapshot.addedMachineFor(instance)?.name,
      machines: _snapshot.machines.isNotEmpty,
      theme: theme,
      selectedId: _modalSelectedId,
      hoveredId: _hoveredId,
      pressedId: _pressedId,
      columns: columns,
      lines: lines,
    );
  }

  /// [id] when the frame on screen still carries a hitbox with it, null
  /// otherwise.
  String? _liveId(String? id) {
    if (id == null) {
      return null;
    }
    for (final MonitorHitbox hitbox in _hitboxes) {
      if (hitbox.id == id) {
        return id;
      }
    }
    return null;
  }

  // --- state --------------------------------------------------------------

  bool get _groupedLocal =>
      _snapshot.view == MonitorView.local && _snapshot.groupedLocal;

  AppTab get _tab =>
      _snapshot.view == MonitorView.remote ? AppTab.remote : AppTab.local;

  /// The layout with the header menus, the list toggle and the console.
  bool get _stacked =>
      fitsStackedDashboard(_lastColumns, _lastLines) &&
      (_groupedLocal || _tab == AppTab.remote);

  String? get _selectedInstance {
    final List<String> instances = _snapshot.instances;
    if (instances.isEmpty ||
        _selectedIndex < 0 ||
        _selectedIndex >= instances.length) {
      return null;
    }
    return instances[_selectedIndex];
  }

  void _clampSelection() {
    _selection.reconcile(_fleet);
    final int count = _snapshot.instances.length;
    if (count == 0) {
      // An unreachable provider or a filter without matches lists nothing;
      // the focus waits for its server.
      if (!_fleet.unavailable && _fleet.instances.isEmpty) _selectedIndex = 0;
      return;
    }
    if (_selectedIndex < 0) {
      _selectedIndex = 0;
    } else if (_selectedIndex >= count) {
      _selectedIndex = count - 1;
    }
  }

  /// Live history for [instance], preferring the sampler (updated by every
  /// sweep) over the snapshot (only as fresh as the last reload).
  List<MetricSample> _historyFor(String instance) {
    final List<MetricSample> sampled = sampler.history(instance);
    return sampled.isEmpty ? _fleet.historyFor(instance) : sampled;
  }

  MetricSample? _latestFor(String instance) =>
      sampler.latest(instance) ?? _fleet.latestFor(instance);

  DateTime _latestDataTime(DateTime previous) => monitorDataTime(
    previous: previous,
    latestSamples: <MetricSample?>[
      for (final String instance in _fleet.instances) _latestFor(instance),
    ],
  );

  /// Fires a sweep and a snapshot reload without waiting for either: a slow
  /// capture must not stall the heartbeat. A cadence kick is dropped while a
  /// refresh runs; a [queue]d one (after an action, or `refresh`) runs as
  /// soon as it finishes, since the running one may predate the action.
  ///
  /// The cadence timestamp moves even on a dropped kick, so a capture that
  /// runs longer than [sweepInterval] is followed by a gap rather than
  /// being re-fired on the very next tick.
  void _kickRefresh({bool queue = false}) {
    _lastSweepKick = DateTime.now();
    _refresher.kick(queue: queue);
  }

  Future<void> _sweepAndReload() async {
    final completed = _finishing.keys.toList();
    try {
      await sampler.sweep();
      final MonitorSnapshot next = await loadSnapshot();
      _applySnapshot(next);
      _dataTime = _latestDataTime(_dataTime);
      _clampSelection();
      if (!next.unavailable) {
        // A complete listing: a server it lacks was deleted, and a new one
        // under the same name must not inherit its chart.
        await sampler.retain(next.instances);
        _consoles.retain(next.instances);
      }
    } finally {
      for (final id in completed) {
        _finishing.remove(id);
      }
      _markDirty();
    }
  }

  /// Puts [next] on screen, closing a detail view or card whose server it no
  /// longer lists.
  void _applySnapshot(MonitorSnapshot next) {
    final Map<String, RuntimeState> states = <String, RuntimeState>{
      for (final String id in next.instances)
        if (next.latestFor(id) case final MetricSample sample) id: sample.state,
    };
    spaceSignals(_states, states).forEach(_layout.space.signal);
    _states = states;
    final bool listed = _snapshot.instances.isNotEmpty;
    _fleet = next;
    _selection.reconcile(next);
    _relist();
    if (listed &&
        _snapshot.instances.isEmpty &&
        next.instances.isNotEmpty &&
        _prompt.mode != PromptMode.filter) {
      // The filter matched only servers that were just deleted.
      _list.filter = '';
      _relist();
    }
  }

  /// Filters and sorts the fleet again. Focus follows its server; one the
  /// filter hides passes it to the row that took its place.
  void _relist() {
    final MonitorSnapshot next = _fleet.listing(
      _list.apply(_fleet, _selection.checked),
    );
    final MonitorReload reload = applyMonitorReload(
      next: next,
      fleet: _fleet.instances,
      focusBasis: _focusBasis,
      selectedIndex: _selectedIndex,
      detailInstance: _detailMode ? _detailInstance : null,
      modalInstance: _modal?.instance,
    );
    _selectedIndex = reload.selectedIndex;
    _focusBasis = reload.focusBasis;
    if (reload.closeDetail) {
      _detailMode = false;
      _detailInstance = '';
    }
    if (reload.closeModal) {
      _closeModal();
    }
    if (_popupTarget != null && !_fleet.instances.contains(_popupTarget)) {
      _closeMenu();
    }
    _snapshot = next;
  }

  /// The server whose console is on screen: the detailed one, or the selected
  /// one while it runs or its console is being read.
  String? get _consoleTarget {
    if (_detailMode) return _detailInstance.isEmpty ? null : _detailInstance;
    final String? instance = _selectedInstance;
    if (instance == null ||
        !_consoleFocused &&
            _latestFor(instance)?.state == RuntimeState.stopped) {
      return null;
    }
    return instance;
  }

  ServerConsole? get _console => _consoles.show(_consoleTarget);
  ConsoleView? get _view => _console?.view;
  Future<T> withPromptLayer<T>(Future<T> Function() flow) =>
      PromptLayer.over(_workspaceRows, flow, theme: theme);

  /// Hands the terminal back for [flow] and takes it again afterwards.
  ///
  /// The restore half runs in a `finally`, so a flow that throws still
  /// leaves the screen owned and repainted rather than half-suspended.
  Future<bool> _suspended(Future<void> Function() flow) async {
    final TermIo io = TermIo.instance;
    bool invalidated = false;
    _motion.stop();
    _consoles.rest();
    await _releaseTerminal(io);
    try {
      await withPromptLayer(() => suspend(flow));
    } finally {
      await _takeTerminal(io);
      // Whatever the flow drew is gone with the alternate screen swap, and
      // anything typed at it must not reach the dashboard as commands. The
      // pointer went with it too: mouse reporting was off for the whole
      // flow, so where it is now is not known until it next moves.
      _last = null;
      _forceFull = true;
      _clearPointer();
      final FlowNotice? notice = FlowNotice.take();
      _notice = null;
      if (notice != null) _report(notice.message);
      // Picks up whatever the flow changed — state, ports, lock and
      // isolation flags — on the next sweep's capture. Queued: a sweep
      // already in flight may have read the state from before the flow.
      invalidated = sessionInvalidated?.call() ?? false;
      if (!invalidated) {
        _kickRefresh(queue: true);
      }
    }
    return invalidated;
  }
}
