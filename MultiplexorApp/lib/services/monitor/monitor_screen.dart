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
import '../../utils/terminal/button.dart';
import '../../utils/terminal/command_palette.dart';
import '../../utils/terminal/frame_patch.dart';
import '../../utils/terminal/nebula.dart';
import '../../utils/terminal/term_events.dart';
import '../../utils/terminal/term_io.dart';
import '../../utils/terminal/theme.dart';
import '../instance_bulk.dart';
import '../runtime_state.dart';
import 'metric_sample.dart';
import 'metrics_sampler.dart';
import 'monitor_cadence.dart';
import 'monitor_detail_model.dart';
import 'monitor_frame_util.dart';
import 'monitor_hitbox.dart';
import 'monitor_keymap.dart';
import 'monitor_modal.dart';
import 'monitor_model.dart';
import 'monitor_nebula.dart';
import 'monitor_operations.dart';
import 'monitor_selection.dart';
import 'monitor_update.dart';
import 'new_server_dialog.dart';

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

/// The detail view re-reads its log tail no more than once per second,
/// however fast frames are drawn.
const Duration _logTailInterval = Duration(seconds: 1);

/// The longest leaving the dashboard waits on a sweep still in flight.
const Duration _settleLimit = Duration(seconds: 2);

/// How many trailing log lines are read for the detail view and the
/// selected card. Both show only the tail that fits, so this is sized for a
/// tall terminal.
const int _logTailLines = 120;

/// Enter the alternate screen buffer and hide the cursor.
const String _enterAltScreen = '\x1B[?1049h\x1B[?25l';

/// Leave the alternate screen buffer and show the cursor.
const String _leaveAltScreen = '\x1B[?1049l\x1B[?25h';

/// The prefix [renderTerminalPatch] puts on a full-frame repaint. A patch
/// that starts with it carries `\n`-separated rows and needs carriage
/// returns added before it can be written in raw mode.
const String _fullFramePrefix = '\x1B[H\x1B[2J';

/// The `b` shortcut follows the active workspace: Local opens its build
/// controls, while Remote opens the fleet bulk-actions menu.
WorkspaceModalAction monitorBuildShortcutAction(MonitorView view) =>
    view == MonitorView.remote
    ? WorkspaceModalAction.bulkActions
    : WorkspaceModalAction.buildTuning;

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
/// [loadSnapshot] rebuilds the workspace view after each sweep,
/// [runCommand] runs silent actions while the dashboard keeps the terminal,
/// [quickAction] handles interactive commands bound to a key,
/// [instanceAction] and [workspaceAction] run the flows behind the two modal
/// cards and the action bars, [readLogTail] reads a log tail for the detail
/// view, and [suspend] runs any of them while this screen is out of the way.
///
/// [suspend] receives a flow to run and is only responsible for running it:
/// the screen brackets the call with its own terminal transitions (leaving
/// the alternate screen and raw mode before, reclaiming both after), so no
/// injected callback can leave the terminal in a half-owned state. Every
/// [instanceAction] and [workspaceAction] call goes through that bracket, so
/// those callbacks are free to prompt.
class MonitorScreen {
  MonitorScreen({
    required this.sampler,
    required this.theme,
    required this.loadSnapshot,
    required this.suspend,
    required this.quickAction,
    required this.runCommand,
    required this.operations,
    this.otherOperationsBusy,
    required this.instanceAction,
    required this.workspaceAction,
    required this.readLogTail,
    this.newServerDialog,
    this.bulkAction,
    this.resumeBuilds,
    Duration sweepInterval = _localSweepInterval,
    this.sweepIntervalProvider,
    this.refreshImmediately = true,
    this.sessionInvalidated,
    this.update,
    MonitorLayout? layout,
    String? initialInstance,
  }) : _layout = layout ?? MonitorLayout(),
       _sweepInterval = sweepInterval,
       _initialInstance = initialInstance;

  final NewServerDialog Function(void Function() redraw)? newServerDialog;
  NewServerDialog? _newServer;
  final MonitorMetricsSource sampler;
  final MonitorOperations operations;
  final bool Function()? otherOperationsBusy;
  final Future<String> Function(
    String instance,
    MonitorCommand command, {
    required bool shortcut,
  })
  runCommand;
  // Keep progress visible until a sweep started after completion has returned.
  final _finishing = <String, String>{};
  bool _pending(String id) =>
      _finishing.containsKey(id) || operations.contains(id);
  bool get _working => operations.busy || otherOperationsBusy?.call() == true;

  void _showNotice(String message) {
    _notice = message;
    _noticeUntil = DateTime.now().add(_noticeLifetime);
    _markDirty();
  }

  void _commandFinished(Map<String, String> finished) {
    _finishing.addAll(finished);
    _markDirty();
    _kickRefresh(queue: true);
  }

  final MonitorLayout _layout;
  final Future<String?> Function()? resumeBuilds;
  final MonitorUpdate? update;
  final MonitorTheme theme;
  final Future<MonitorSnapshot> Function() loadSnapshot;
  final Future<void> Function(Future<void> Function() flow) suspend;
  final Future<void> Function(String instance, MonitorAction action)
  quickAction;
  final Future<void> Function(String instance, InstanceModalAction action)
  instanceAction;
  final Future<void> Function(
    WorkspaceModalAction action,
    String? selectedInstance,
  )
  workspaceAction;
  final Future<List<String>> Function(String logPath, int maxLines) readLogTail;
  final Future<void> Function(
    List<String> instances,
    InstanceBulkAction? action,
    MonitorSnapshot snapshot,
  )?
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

  MonitorSnapshot _snapshot = const MonitorSnapshot(
    instances: <String>[],
    history: <String, List<MetricSample>>{},
    consumerName: '',
  );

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

  /// The id of the region the pointer is currently over, and the id the
  /// pointer went down on and has not been released over yet. Both name a
  /// hitbox from the frame on screen; either is cleared the moment the id it
  /// names stops being part of that frame (see [_liveId]).
  String? _hoveredId;
  String? _pressedId;

  /// The modal card on screen, or null when there is none. While it is
  /// non-null it owns pointer and keyboard input outright: nothing behind it
  /// is clickable and global bindings cannot leak through the card.
  MonitorModalState? _modal;
  CommandPalette? _palette;
  String? _paletteTarget;
  String? _lastFailure;

  /// The enabled modal button carrying keyboard focus. Null means the first
  /// enabled button, which lets a newly opened card render focus immediately
  /// before its hitboxes have been published.
  String? _modalSelectedId;
  List<MonitorHitbox> _modalKeyboardGrid = const [];

  int _selectedIndex = 0;
  final MonitorSelection _selection = MonitorSelection();
  Duration _range = monitorRanges.first;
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
  List<String> _logLines = const <String>[];

  /// The instance [_logLines] belong to.
  String? _logInstance;
  DateTime? _logReadAt;
  bool _readingLog = false;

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
    if (initial != null && _snapshot.instances.contains(initial)) {
      _selectedIndex = _snapshot.instances.indexOf(initial);
    }
    _resetViewState();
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
    _logLines = const <String>[];
    _logInstance = null;
    _logReadAt = null;
    _newServer = null;
    _palette = null;
    _modal = null;
    _modalSelectedId = null;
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
    io.enableMouse();
    io.drainInput();
  }

  void _leaveScreen(TermIo io) {
    io.disableMouse();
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
          _palette == null &&
          _newServer == null) {
        return const MonitorUpdateRequested();
      }

      if (DateTime.now().difference(_lastSweepKick) >= sweepInterval) {
        _kickRefresh();
      }

      if (event != null) {
        _redraw.markDirty();
        final MonitorResult? result = await _handleEvent(event);
        if (_working &&
            (result is MonitorQuit || result is MonitorUpdateRequested)) {
          _showNotice('Server actions in progress · try again when done');
        } else if (result != null) {
          return result;
        }
      }

      _refreshLogTail();
      _render(io);

      if (!_pumped) {
        // The read and the render are both synchronous, so an idle
        // dashboard would spin here without ever handing control back to
        // the VM: no sweep would ever complete and the SIGINT watcher would
        // never fire. This window is what lets them run.
        await Future<void>.delayed(_yieldWindow);
      }
    }
  }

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
    if (operations.takeNotice() case final message?) {
      if (message.startsWith('Failed · ')) {
        _lastFailure = message.substring('Failed · '.length);
        _showNotice('Failed · f details · $_lastFailure');
      } else if (_notice?.startsWith('Failed · ') != true ||
          DateTime.now().isAfter(_noticeUntil)) {
        _showNotice(message);
        _noticeUntil = DateTime.now().add(const Duration(seconds: 3));
      }
    }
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
    final int activityFrame =
        !_detailMode &&
            fitsStackedDashboard(columns, lines) &&
            (_groupedLocal || _snapshot.view == MonitorView.remote)
        ? tick
        : -1;
    final DateTime chartNow = _dataTime;
    final MonitorModalState? modal = _modal;
    // Nothing behind a modal is clickable, so nothing behind one is drawn as
    // if it were: the base frame is built with no pointer at all and the
    // pointer is spent on the card instead.
    final String? baseHovered = modal == null ? _hoveredId : null;
    final String? basePressed = modal == null ? _pressedId : null;
    final pending = {..._finishing, ...operations.pending};
    final notice = wallClock.isBefore(_noticeUntil) ? _notice : null;
    final MonitorFrame content = _detailMode
        ? buildDetailFrame(
            instance: _detailInstance,
            pending: pending[_detailInstance],
            notice: notice,
            history: _historyFor(_detailInstance),
            logLines: _logLines,
            frame: activityFrame,
            columns: columns,
            lines: lines,
            theme: theme,
            range: _range,
            now: chartNow,
            hoveredId: baseHovered,
            pressedId: basePressed,
          )
        : buildMonitorFrame(
            interactive: true,
            monitorLayout: _layout,
            snapshot: _snapshot,
            checkedInstances: _selection.checked,
            selectedIndex: _selectedIndex,
            frame: activityFrame,
            columns: columns,
            lines: lines,
            theme: theme,
            range: _range,
            now: chartNow,
            clockNow: wallClock.toUtc(),
            updateLabel: update?.state == MonitorUpdateState.available
                ? update?.label
                : null,
            updateChecking: update?.state == MonitorUpdateState.checking,
            hoveredId: baseHovered,
            pressedId: basePressed,
            pending: pending,
            notice: notice,
            logLines:
                _snapshot.view == MonitorView.local &&
                    _logInstance != null &&
                    _logInstance == _selectedInstance
                ? _logLines
                : null,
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
        : _newServer?.render(base, columns, lines, theme) ??
              (modal == null ? base : _overlay(modal, base, columns, lines));
    _nebula = frame is NebulaFrame ? frame : null;
    if (_nebula == null) {
      _motion.stop();
    } else {
      _motion.start();
    }
    _hitboxes = frame.hitboxes;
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

    final text = frame is! NebulaFrame && modal == null && _newServer == null
        ? frame.rows.map((row) => theme.surface(row, theme.canvas)).join('\n')
        : frame.rows.join('\n');
    _writeFrame(io, text);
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
      io.enableMouse();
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
  /// them. The workspace card ignores both.
  MonitorFrame _overlay(
    MonitorModalState modal,
    MonitorFrame base,
    int columns,
    int lines,
  ) {
    final String instance = switch (modal) {
      InstanceModal(instance: final String name) => name,
      WorkspaceModal() => '',
    };
    final InstanceFlags flags = _snapshot.flagsFor(instance);
    return overlayModal(
      base: base,
      modal: modal,
      latest: instance.isEmpty ? null : _latestFor(instance),
      locked: flags.locked,
      isolated: flags.isolated,
      remote: _snapshot.view == MonitorView.remote,
      networks: _groupedLocal || _snapshot.consumerName == 'plugin',
      operationBlockReason: instance.isEmpty
          ? null
          : _snapshot.operationBlockReasonFor(instance),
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

  /// The server-row hitboxes from the most recently rendered frame — the
  /// only kind the main view has to hit-test against today.
  List<MonitorHitbox> _hits() => _hitboxes
      .where(
        (MonitorHitbox hitbox) =>
            hitbox.kind == MonitorHitKind.serverRow ||
            hitbox.kind == MonitorHitKind.listArea,
      )
      .toList(growable: false);

  bool get _groupedLocal =>
      _snapshot.view == MonitorView.local && _snapshot.groupedLocal;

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
    _selection.reconcile(_snapshot);
    final int count = _snapshot.instances.length;
    if (count == 0) {
      // An unreachable provider lists nothing; the focus waits for it.
      if (!_snapshot.unavailable) _selectedIndex = 0;
      return;
    }
    if (_selectedIndex < 0) {
      _selectedIndex = 0;
    } else if (_selectedIndex >= count) {
      _selectedIndex = count - 1;
    }
  }

  void _moveSelection(int delta) {
    final int count = _snapshot.instances.length;
    if (count == 0) {
      return;
    }
    // Clamped, not wrapped: a wheel roll past the last server should stop
    // there rather than jump the selection to the top of the list.
    final int next = _selectedIndex + delta;
    _selectedIndex = next < 0
        ? 0
        : next >= count
        ? count - 1
        : next;
  }

  /// Live history for [instance], preferring the sampler (updated by every
  /// sweep) over the snapshot (only as fresh as the last reload).
  List<MetricSample> _historyFor(String instance) {
    final List<MetricSample> sampled = sampler.history(instance);
    return sampled.isEmpty ? _snapshot.historyFor(instance) : sampled;
  }

  MetricSample? _latestFor(String instance) =>
      sampler.latest(instance) ?? _snapshot.latestFor(instance);

  DateTime _latestDataTime(DateTime previous) => monitorDataTime(
    previous: previous,
    latestSamples: <MetricSample?>[
      for (final String instance in _snapshot.instances) _latestFor(instance),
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
      }
    } finally {
      for (final id in completed) {
        _finishing.remove(id);
      }
      _markDirty();
    }
  }

  /// Puts [next] on screen, carrying focus over by identity and closing a
  /// detail view or card whose server it no longer lists.
  void _applySnapshot(MonitorSnapshot next) {
    final MonitorModalState? modal = _modal;
    final MonitorReload reload = applyMonitorReload(
      next: next,
      focusBasis: _focusBasis,
      selectedIndex: _selectedIndex,
      detailInstance: _detailMode ? _detailInstance : null,
      modalInstance: modal is InstanceModal ? modal.instance : null,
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
    _snapshot = next;
  }

  /// The instance whose log tail is on screen: the detailed one, or the
  /// selected Local server under its card. Remote servers have no readable
  /// log file.
  String? get _logTarget {
    if (_detailMode) return _detailInstance.isEmpty ? null : _detailInstance;
    final instance = _selectedInstance;
    if (instance == null ||
        _snapshot.view != MonitorView.local ||
        _latestFor(instance)?.state == RuntimeState.stopped) {
      return null;
    }
    return instance;
  }

  /// Refreshes the visible log tail at most once per [_logTailInterval], and
  /// at once when the target changes, off the render path so a slow read
  /// cannot stall the heartbeat.
  void _refreshLogTail() {
    final String? instance = _logTarget;
    if (instance == null || _readingLog) {
      return;
    }
    final DateTime now = DateTime.now();
    final DateTime? readAt = _logReadAt;
    if (instance == _logInstance &&
        readAt != null &&
        now.difference(readAt) < _logTailInterval) {
      return;
    }
    _logReadAt = now;

    final String? logPath = _latestFor(instance)?.logPath;
    if (logPath == null || logPath.isEmpty) {
      if (_logInstance != instance) _markDirty();
      _logInstance = instance;
      _logLines = const <String>['no log yet'];
      return;
    }
    _readingLog = true;
    unawaited(_readLogTailInto(instance, logPath));
  }

  Future<void> _readLogTailInto(String instance, String logPath) async {
    try {
      final List<String> lines = await readLogTail(logPath, _logTailLines);
      if (_logTarget != instance) {
        // The view moved on while the read was in flight. Publishing now
        // would put one server's log under another server's header.
        return;
      }
      if (_logInstance != instance || !_sameLines(_logLines, lines)) {
        _logInstance = instance;
        _logLines = lines;
        _markDirty();
      }
    } catch (_) {
      // Unreadable right now (rotated, permissions): keep showing the last
      // tail we got rather than blanking the panel.
    } finally {
      _readingLog = false;
    }
  }

  static bool _sameLines(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (int index = 0; index < a.length; index++) {
      if (a[index] != b[index]) return false;
    }
    return true;
  }

  // --- input --------------------------------------------------------------

  Future<MonitorResult?> _handleEvent(TermEvent event) async {
    final palette = _palette;
    if (palette != null) {
      final id = palette.handle(event);
      if (!palette.closed) return null;
      _palette = null;
      _clearPointer();
      if (id == null) return null;
      return _dispatchCommand(id);
    }
    final dialog = _newServer;
    if (dialog != null) {
      final result = dialog.handle(event, _hitboxes);
      if (result == NewServerResult.pending) return null;
      _newServer = null;
      _clearPointer();
      if (result == NewServerResult.cancel) return null;
      final invalidated = await _suspended(() => dialog.create(dialog.draft));
      return invalidated ? const MonitorSwitchConsumer() : null;
    }
    _clampSelection();
    if (_modal == null) {
      if (!_detailMode &&
          event.kind == TermEventKind.char &&
          event.char == 'V') {
        return _activateBase(serverVersionsHitId);
      }
      if (event.kind == TermEventKind.ctrlK ||
          event.kind == TermEventKind.char && event.char == '?') {
        _openPalette(help: event.kind != TermEventKind.ctrlK);
        return null;
      }
      if (event.kind == TermEventKind.char &&
          event.char == 'f' &&
          _lastFailure != null) {
        _openFailure();
        return null;
      }
    }
    if (_modal == null &&
        !_detailMode &&
        event.kind == TermEventKind.char &&
        event.char == 'h' &&
        _hitboxes.any((box) => box.id == serverListHitId)) {
      return _activateBase(serverListHitId);
    }
    final MonitorAction action = monitorActionForEvent(
      event,
      groupedLocal: _groupedLocal,
    );
    if (_groupedLocal &&
        !_detailMode &&
        _modal == null &&
        event.kind == TermEventKind.char &&
        event.char == 'z' &&
        resumeBuilds != null) {
      final message = await resumeBuilds!();
      if (message != null) {
        _notice = message;
        _noticeUntil = DateTime.now().add(_noticeLifetime);
        _kickRefresh(queue: true);
      }
      return null;
    }
    if (action == MonitorAction.repaint) {
      // Repaint precedes modal hotkeys, which otherwise accept uppercase
      // letters and could treat Shift+R as the modal's restart shortcut.
      _last = null;
      _forceFull = true;
      _incrementalCharactersSinceFullFrame = 0;
      _geometry.reset();
      _clearPointer();
      TermIo.instance.enableMouse();
      return null;
    }
    if (event.kind == TermEventKind.mouseMove) {
      _hoveredId = _hitAt(event);
      return null;
    }
    if (event.kind == TermEventKind.mouseDown) {
      _handleMouseDown(event);
      return null;
    }
    if (event.kind == TermEventKind.mouseUp) {
      return _handleMouseUp(event);
    }
    if (_modal != null) {
      return _handleModalKeyboard(event);
    }
    if (event.kind == TermEventKind.wheelUp ||
        event.kind == TermEventKind.wheelDown) {
      return _handleWheel(event, action);
    }
    return _handleAction(action);
  }

  /// The id of the region under [event]'s pointer, or null when it is over
  /// nothing clickable. Terminal coordinates are 1-based and hitboxes are
  /// 0-based, which is the whole of the conversion.
  String? _hitAt(TermEvent event) =>
      hitTest(_hitboxes, row: event.row - 1, col: event.col - 1);

  /// Arms the region under the pointer. Nothing runs on the way down: an
  /// action fires only when the button comes back up over the same region,
  /// so a press that slides off is a press the user took back.
  ///
  /// The hover moves too, for the terminals that report presses but not
  /// motion — without it the chip being pressed would never light.
  void _handleMouseDown(TermEvent event) {
    if (event.button != 0) {
      _pressedId = null;
      return;
    }
    final String? id = _hitAt(event);
    _hoveredId = id;
    _pressedId = id;
    if (_modal != null &&
        _hitboxes.any(
          (MonitorHitbox hitbox) =>
              hitbox.kind == MonitorHitKind.button && hitbox.id == id,
        )) {
      _modalSelectedId = id;
    }
  }

  /// Keyboard and wheel handling while a card is open. It is deliberately
  /// resolved before the dashboard keymap so modal hotkeys win over global
  /// bindings and no action behind the card can fire.
  Future<MonitorResult?> _handleModalKeyboard(TermEvent event) async {
    final MonitorModalState? modal = _modal;
    if (modal == null) {
      return null;
    }
    final ModalMove? move = switch (event.kind) {
      TermEventKind.arrowUp || TermEventKind.wheelUp => ModalMove.up,
      TermEventKind.arrowDown || TermEventKind.wheelDown => ModalMove.down,
      TermEventKind.arrowLeft => ModalMove.left,
      TermEventKind.arrowRight => ModalMove.right,
      _ => null,
    };
    if (move != null) {
      _modalSelectedId = moveModalSelection(
        _modalKeyboardGrid,
        _modalSelectedId,
        move,
      );
      _clearPointer();
      return null;
    }
    if (event.kind == TermEventKind.enter) {
      final List<String> ids = _modalButtonIds();
      final String? selected = ids.contains(_modalSelectedId)
          ? _modalSelectedId
          : ids.isEmpty
          ? null
          : ids.first;
      return selected == null ? null : _activateModal(modal, selected);
    }
    if (event.kind == TermEventKind.delete && modal is InstanceModal) {
      final id = instanceModalHitId(InstanceModalAction.delete);
      if (_hitboxes.any((box) => box.id == id)) {
        return _activateModal(modal, id);
      }
      return null;
    }
    if (event.kind == TermEventKind.char) {
      final String? id = modalActionIdForHotkey(_hitboxes, event.char);
      if (id != null) {
        _modalSelectedId = id;
        return _activateModal(modal, id);
      }
    }
    return _handleAction(
      monitorActionForEvent(event, groupedLocal: _groupedLocal),
    );
  }

  List<String> _modalButtonIds() => _modalKeyboardGrid
      .where((MonitorHitbox hitbox) => hitbox.kind == MonitorHitKind.button)
      .map((MonitorHitbox hitbox) => hitbox.id)
      .toList(growable: false);

  /// Releases the armed region, and activates it when the pointer came back
  /// up over the same one.
  Future<MonitorResult?> _handleMouseUp(TermEvent event) async {
    final String? pressed = _pressedId;
    _pressedId = null;
    final String? id = _hitAt(event);
    // Click-only reporting intentionally has no persistent hover state. The
    // pressed chip flashes while held and returns to rest on release.
    _hoveredId = null;
    final String? target = monitorReleaseTarget(
      pressedId: pressed,
      releasedId: id,
      primaryButton: event.button == 0,
    );
    if (target == null) {
      return null;
    }
    return _activate(target);
  }

  /// The wheel means "scroll the list" over the server list and "change the
  /// window" anywhere else, because everywhere else is charts. In the detail
  /// view the whole screen is charts, so it always changes the window. With
  /// a modal open it means nothing at all: the dashboard behind the card is
  /// not being read, and silently re-windowing its charts is not an answer
  /// to a scroll aimed at the card.
  ///
  /// Derive the list bounds from its visible rows.
  /// The row band is one row wider at each end than the hitboxes: a clipped
  /// list spends that row on a `+N more` marker, which is part of the list
  /// even though it is deliberately not a click target.
  MonitorResult? _handleWheel(TermEvent event, MonitorAction action) {
    if (_modal != null) {
      return null;
    }
    if (!_detailMode) {
      final List<MonitorHitbox> hits = _hits();
      if (hits.isNotEmpty) {
        int colStart = hits.first.colStart;
        int colEnd = hits.first.colEnd;
        int rowStart = hits.first.row;
        int rowEnd = hits.first.row;
        for (final MonitorHitbox hit in hits.skip(1)) {
          if (hit.colStart < colStart) colStart = hit.colStart;
          if (hit.colEnd > colEnd) colEnd = hit.colEnd;
          if (hit.row < rowStart) rowStart = hit.row;
          if (hit.row > rowEnd) rowEnd = hit.row;
        }
        final int row = event.row - 1;
        final int col = event.col - 1;
        if (col >= colStart &&
            col < colEnd &&
            row >= rowStart - 1 &&
            row <= rowEnd + 1) {
          _moveSelection(action == MonitorAction.up ? -1 : 1);
          return null;
        }
      }
    }
    _range = nextRange(_range);
    return null;
  }

  // --- activation ----------------------------------------------------------

  /// Runs whatever [id] names. The modal owns every id while it is open, so
  /// the two routes never overlap.
  Future<MonitorResult?> _activate(String id) async {
    final MonitorModalState? modal = _modal;
    return modal == null ? _activateBase(id) : _activateModal(modal, id);
  }

  /// Activation on the dashboard itself: server rows, the selection bar, the
  /// workspace bar, and the range chip.
  ///
  /// Every case is one of [monitorBarHitIds] (or [rangeHitId], or a
  /// [serverHitPrefix] row), named from `monitor_hitbox.dart` — the same
  /// constants the builders draw their chips from, so this switch and the
  /// bars cannot drift apart on an id.
  Future<MonitorResult?> _activateBase(String id) async {
    if (_groupedLocal && id.startsWith(primaryHitPrefix)) {
      final String instance = id.substring(primaryHitPrefix.length);
      final int index = _snapshot.instances.indexOf(instance);
      if (index >= 0) {
        _selectedIndex = index;
        return _runInstanceAction(InstanceModalAction.makeActive);
      }
      return null;
    }
    if (id.startsWith(serverCheckHitPrefix)) {
      final String instance = id.substring(serverCheckHitPrefix.length);
      final int index = _snapshot.instances.indexOf(instance);
      if (index >= 0) {
        _selection.toggle(instance, _snapshot);
        _selectedIndex = index;
      }
      return null;
    }
    if (id.startsWith(serverHitPrefix)) {
      _activateServerRow(id.substring(serverHitPrefix.length));
      return null;
    }
    switch (id) {
      case failureHitId:
        _openFailure();
      case commandsHitId:
        _openPalette();
      case shortcutsHitId:
        _openPalette(help: true);
      case updateHitId:
        return _updateAction();
      case selectAllHitId:
        _selection.toggleAll(_snapshot);
      case clearSelectionHitId:
        _selection.clear();
      case bulkStartHitId:
        return _runBulkAction(InstanceBulkAction.start);
      case bulkStopHitId:
        return _runBulkAction(InstanceBulkAction.stop);
      case bulkRestartHitId:
        return _runBulkAction(InstanceBulkAction.restart);
      case bulkDeleteHitId:
        return _runBulkAction(InstanceBulkAction.delete);
      case actStopHitId:
        return _runInstanceAction(InstanceModalAction.stop);
      case actRestartHitId:
        return _runInstanceAction(InstanceModalAction.restart);
      case actConsoleHitId:
        return _runInstanceAction(InstanceModalAction.console);
      case actDetailHitId:
        _enterDetail();
      case actMoreHitId:
        _openInstanceModal(_actionTarget());
      case wsNewHitId:
        return _runWorkspaceAction(WorkspaceModalAction.newInstance);
      case wsBuildsHitId:
        return _runWorkspaceAction(WorkspaceModalAction.pullBuilds);
      case wsProjectsHitId:
        return _runWorkspaceAction(WorkspaceModalAction.projects);
      case wsTuningHitId:
        return _runWorkspaceAction(WorkspaceModalAction.buildTuning);
      case wsConsumerHitId:
        // The one hand-off that still ends the session: a new profile means
        // a new sampler and a new trend store.
        return _groupedLocal ? null : const MonitorSwitchConsumer();
      case wsConsolesHitId:
        return _runQuickAction(MonitorAction.consolesGrid);
      case wsConnectHitId:
        return _runWorkspaceAction(WorkspaceModalAction.connect);
      case workspaceHeaderHitId:
      case wsMoreHitId:
        _modal = const WorkspaceModal();
        _modalSelectedId = null;
        _clearPointer();
      case rangeHitId:
        _range = nextRange(_range);
      case viewSwitchHitId:
        return const MonitorSwitchView();
      case serverVersionsHitId:
        if (_snapshot.view == MonitorView.local && newServerDialog != null) {
          _clearPointer();
          _newServer = newServerDialog!(_markDirty)
            ..showSoftware(_actionTarget());
        }
      case serverListHitId:
        _layout.toggleList();
        _clearPointer();
      case SpaceBackground.id:
        _layout.space.toggle();
    }
    return null;
  }

  /// A click on a server row selects it; a click on the row that is already
  /// selected opens its card. A row naming an instance the snapshot no
  /// longer has does nothing.
  void _activateServerRow(String instance) {
    final int index = _snapshot.instances.indexOf(instance);
    if (index < 0) {
      return;
    }
    if (_selectedInstance == instance ||
        _groupedLocal && !fitsStackedDashboard(_lastColumns, _lastLines)) {
      _selectedIndex = index;
      _openInstanceModal(instance);
      return;
    }
    _selectedIndex = index;
  }

  /// Activation inside a modal card: a button runs its action, the card
  /// itself swallows the click, and anything outside the card dismisses.
  ///
  /// Dismiss the card and keep its original target even if the list moved.
  Future<MonitorResult?> _activateModal(
    MonitorModalState modal,
    String id,
  ) async {
    if (id == modalScrimHitId) {
      _closeModal();
      return null;
    }
    if (id == modalCardHitId) {
      return null;
    }
    switch (modal) {
      case InstanceModal(instance: final String instance):
        if (id == actDetailHitId) {
          _closeModal();
          _enterDetail();
          return null;
        }
        final InstanceModalAction? action = instanceModalActionForId(id);
        if (action == null) {
          return null;
        }
        _closeModal();
        return _runInstanceAction(action, instance: instance);
      case WorkspaceModal():
        final WorkspaceModalAction? action = workspaceModalActionForId(id);
        if (action == null) {
          return null;
        }
        _closeModal();
        return _runWorkspaceAction(action);
    }
  }

  void _startCommand(
    String target,
    MonitorCommand command, {
    bool shortcut = false,
  }) {
    final label =
        command == MonitorCommand.restart &&
            shortcut &&
            _latestFor(target)?.state == RuntimeState.stopped
        ? MonitorCommand.start.label
        : command.label;
    operations.start({
      target: label,
    }, () => runCommand(target, command, shortcut: shortcut));
  }

  Future<MonitorResult?> _runInstanceAction(
    InstanceModalAction action, {
    String? instance,
  }) async {
    final target = instance ?? _actionTarget();
    if (target == null ||
        _pending(target) ||
        _instanceOperationBlocked(target, action)) {
      return null;
    }
    final command = MonitorCommand.forButton(
      action,
      remote: _snapshot.view == MonitorView.remote,
    );
    if (command != null) {
      _startCommand(target, command);
      return null;
    }
    final bool invalidated = await _suspended(
      () => instanceAction(target, action),
    );
    return invalidated ? const MonitorSwitchConsumer() : null;
  }

  Future<MonitorResult?> _runWorkspaceAction(
    WorkspaceModalAction action,
  ) async {
    if (operations.busy &&
        (action == WorkspaceModalAction.startAll ||
            action == WorkspaceModalAction.stopAll ||
            action == WorkspaceModalAction.wipe ||
            action == WorkspaceModalAction.bulkActions)) {
      _showNotice('Wait for the current server actions to finish');
      return null;
    }
    if (action == WorkspaceModalAction.newInstance && newServerDialog != null) {
      _clearPointer();
      _newServer = newServerDialog!(_markDirty);
      return null;
    }
    final target = action == WorkspaceModalAction.newInstance
        ? null
        : _actionTarget();
    if (action == WorkspaceModalAction.stopAll && _groupedLocal) {
      // Like Start all, keep this scoped to the selected consumer.
      if (target == null || bulkAction == null) {
        _showNotice('No running servers');
        return null;
      }
      final snapshot = _snapshot;
      final profile = snapshot.consumerFor(target);
      final targets = snapshot.instances
          .where((id) => snapshot.consumerFor(id) == profile)
          .toList();
      if (targets.any(_pending)) return null;
      await bulkAction!(targets, InstanceBulkAction.stop, snapshot);
      return null;
    }
    final bool invalidated = await _suspended(
      () => workspaceAction(action, target),
    );
    return invalidated ? const MonitorSwitchConsumer() : null;
  }

  Future<MonitorResult?> _runBulkAction(InstanceBulkAction? action) async {
    final Future<void> Function(
      List<String>,
      InstanceBulkAction?,
      MonitorSnapshot,
    )?
    callback = bulkAction;
    if (callback == null || _detailMode) return null;
    // Capture exact identities before suspending. Refreshes or focus changes
    // while the user reviews a confirmation cannot redirect the operation.
    final MonitorSnapshot snapshot = _snapshot;
    final List<String> targets = _selection.targets(snapshot);
    if (targets.isEmpty ||
        targets.any(_pending) ||
        action != null &&
            !targets.any(
              (String target) => monitorBulkEligible(_snapshot, target, action),
            )) {
      return null;
    }
    if (snapshot.view == MonitorView.local &&
        action != null &&
        action != InstanceBulkAction.delete) {
      // Direct local power actions schedule silent work. Pickers and
      // destructive confirmations still require the prompt layer.
      await callback(targets, action, snapshot);
      return null;
    }
    final bool invalidated = await _suspended(
      () => callback(targets, action, snapshot),
    );
    return invalidated ? const MonitorSwitchConsumer() : null;
  }

  void _openInstanceModal(String? instance) {
    if (instance == null || instance.isEmpty || _pending(instance)) {
      return;
    }
    _modal = InstanceModal(instance);
    _modalSelectedId =
        _latestFor(instance)?.state == RuntimeState.running &&
            _snapshot.operationBlockReasonFor(instance) == null
        ? instanceModalHitId(InstanceModalAction.console)
        : null;
    _clearPointer();
  }

  void _closeModal() {
    _modal = null;
    _modalSelectedId = null;
    _clearPointer();
  }

  void _enterDetail() {
    if (_detailMode) {
      return;
    }
    final String? instance = _selectedInstance;
    if (instance == null) {
      return;
    }
    _detailMode = true;
    _detailInstance = instance;
    if (_logInstance != instance) {
      _logLines = const <String>[];
      _logInstance = null;
    }
  }

  Future<MonitorResult?> _handleAction(MonitorAction action) async {
    if (action == MonitorAction.back) {
      switch (monitorBackTarget(
        modalOpen: _modal != null,
        detailOpen: _detailMode,
      )) {
        case MonitorBackTarget.modal:
          _closeModal();
          return null;
        case MonitorBackTarget.detail:
          _detailMode = false;
          _detailInstance = '';
          return null;
        case MonitorBackTarget.dashboard:
          if (!_selection.isEmpty) {
            _selection.clear();
            return null;
          }
          if (_layout.listHidden) {
            _layout.toggleList();
            return null;
          }
          return const MonitorQuit();
      }
    }
    if (_modal != null) {
      // Modal button input is handled before this method. Escape takes the
      // card down, quit still quits, and every other unmatched global action
      // stays inert rather than reaching the dashboard underneath it.
      return action == MonitorAction.quit ? const MonitorQuit() : null;
    }
    switch (action) {
      case MonitorAction.update:
        return _detailMode ? null : _updateAction();
      case MonitorAction.up:
        _moveSelection(-1);
        return null;
      case MonitorAction.down:
        _moveSelection(1);
        return null;
      case MonitorAction.open:
        if (_groupedLocal && !_detailMode && _snapshot.instances.isEmpty) {
          return _runWorkspaceAction(WorkspaceModalAction.newInstance);
        }
        // What `enter` used to hand back to the caller is now a card drawn
        // over this frame: same actions, without leaving the dashboard.
        _openInstanceModal(_actionTarget());
        return null;
      case MonitorAction.detail:
        _enterDetail();
        return null;
      case MonitorAction.toggleSelection:
        final String? focused = _selectedInstance;
        if (!_detailMode && focused != null) {
          _selection.toggle(focused, _snapshot);
        }
        return null;
      case MonitorAction.setPrimary:
        return _detailMode
            ? null
            : _runInstanceAction(InstanceModalAction.makeActive);
      case MonitorAction.selectAll:
        if (!_detailMode) _selection.toggleAll(_snapshot);
        return null;
      case MonitorAction.clearSelection:
        if (!_detailMode) _selection.clear();
        return null;
      case MonitorAction.back:
        // Handled above so modal/detail precedence is explicit.
        return null;
      case MonitorAction.stop:
        if (!_detailMode && !_selection.isEmpty) {
          return _runBulkAction(InstanceBulkAction.stop);
        }
        return _runQuickAction(action);
      case MonitorAction.delete:
        if (_detailMode) return null;
        if (!_selection.isEmpty) {
          return _runBulkAction(InstanceBulkAction.delete);
        }
        return _runInstanceAction(InstanceModalAction.delete);
      case MonitorAction.restart:
      case MonitorAction.kill:
      case MonitorAction.console:
      case MonitorAction.consolesGrid:
        return _runQuickAction(action);
      case MonitorAction.newInstance:
        return _runWorkspaceAction(WorkspaceModalAction.newInstance);
      case MonitorAction.projects:
        return _runWorkspaceAction(WorkspaceModalAction.projects);
      case MonitorAction.attention:
        if (!_groupedLocal) return null;
        return _runWorkspaceAction(WorkspaceModalAction.attention);
      case MonitorAction.buildMenu:
        if (!_detailMode && !_selection.isEmpty) return _runBulkAction(null);
        return _runWorkspaceAction(monitorBuildShortcutAction(_snapshot.view));
      case MonitorAction.workspaceCard:
        // The detail view has neither workspace control.
        if (!_detailMode) {
          _modal = const WorkspaceModal();
          _modalSelectedId = null;
          _clearPointer();
        }
        return null;
      case MonitorAction.switchView:
        return const MonitorSwitchView();
      case MonitorAction.switchConsumer:
        return _groupedLocal ? null : const MonitorSwitchConsumer();
      case MonitorAction.cycleRange:
        _range = nextRange(_range);
        return null;
      case MonitorAction.refresh:
        _kickRefresh(queue: true);
        return null;
      case MonitorAction.repaint:
        // Handled before modal hotkeys in _handleEvent.
        return null;
      case MonitorAction.quit:
        return const MonitorQuit();
      case MonitorAction.none:
        return null;
    }
  }

  /// The instance a per-instance action applies to: the one being detailed,
  /// or the selected row on the main view. Null when there is nothing to
  /// act on.
  String? _actionTarget() {
    if (_detailMode) {
      return _detailInstance.isEmpty ? null : _detailInstance;
    }
    return _selectedInstance;
  }

  void _openFailure() {
    if (_lastFailure case final message?) {
      _clearPointer();
      _palette = CommandPalette.message(message);
    }
  }

  List<PaletteEntry> _commands({required bool help}) {
    final remote = _snapshot.view == MonitorView.remote;
    final target = _actionTarget();
    final flags = _snapshot.flagsFor(target ?? '');
    final checked = !_selection.isEmpty && !_detailMode;
    final buttons = target == null || _pending(target)
        ? const <ButtonSpec>[]
        : monitorMenuButtons(
            InstanceModal(target),
            remote: remote,
            latest: _latestFor(target),
            locked: flags.locked,
            isolated: flags.isolated,
            instanceBlocked: _snapshot.operationBlockReasonFor(target) != null,
          ).toList();
    return [
      if (help) ...[
        const PaletteEntry('', 'Find a command', 'Ctrl+K'),
        const PaletteEntry('', 'Shortcuts', '?'),
        if (!_detailMode) const PaletteEntry('', 'Move selection', '↑ ↓'),
        const PaletteEntry('', 'Back one level', 'Esc'),
        const PaletteEntry('', 'Quit', 'q'),
        const PaletteEntry('', 'Redraw', 'R'),
        if (!_detailMode) ...[
          const PaletteEntry('', 'Check server', 'v'),
          const PaletteEntry('', 'Select or clear all', 'a'),
          const PaletteEntry('', 'Clear checks', 'x'),
          if (!remote) const PaletteEntry('', 'Make primary', 'Space'),
          const PaletteEntry('', 'Delete with confirmation', 'Del / ⌫'),
          if (checked) const PaletteEntry('', 'Selected actions', 'b'),
          if (!remote) const PaletteEntry('', 'Resume builds', 'z'),
        ],
        const PaletteEntry('', 'Stop server or checked rows', 'S'),
        const PaletteEntry('', 'Force stop', 'X'),
        const PaletteEntry('', 'Open console', 'O'),
        const PaletteEntry('', 'Stopped server', '○'),
      ],
      if (target != null && !_detailMode)
        const PaletteEntry(actDetailHitId, 'Server details', 'd'),
      if (target != null && !_pending(target))
        const PaletteEntry(actMoreHitId, 'Server actions', 'Enter'),
      if (!help && target != null)
        for (final button in buttons)
          if (!button.danger && button.id != actDetailHitId)
            PaletteEntry(
              button.id,
              button.label,
              switch (instanceModalActionForId(button.id)) {
                InstanceModalAction.console => 'O',
                InstanceModalAction.stop when !checked => 'S',
                InstanceModalAction.makeActive => 'Space',
                _ => '',
              },
            ),
      if (_lastFailure != null)
        const PaletteEntry(failureHitId, 'Last error', 'f'),
      if (!_detailMode) ...[
        const PaletteEntry(wsNewHitId, 'New server', '+ / n'),
        if (!remote && newServerDialog != null)
          const PaletteEntry(
            serverVersionsHitId,
            'Refresh server software versions',
            'V',
          ),
        if (fitsStackedDashboard(_lastColumns, _lastLines) &&
            _snapshot.instances.isNotEmpty)
          PaletteEntry(
            serverListHitId,
            _layout.listHidden ? 'Show server list' : 'Hide server list',
            'h',
          ),
        const PaletteEntry(wsMoreHitId, 'Workspace', 'w'),
        if (!remote) const PaletteEntry(wsConsolesHitId, 'All consoles', 'g'),
        if (remote) const PaletteEntry(wsConnectHitId, 'Connection', 'c'),
        if (!remote) const PaletteEntry('attention', 'Build issues', '!'),
        if (checked && !help)
          const PaletteEntry('checked', 'Selected actions', 'b'),
        if (update != null)
          const PaletteEntry(updateHitId, 'Check for Multiplexor updates', 'u'),
      ],
      const PaletteEntry(wsProjectsHitId, 'Projects', 'p'),
      const PaletteEntry(rangeHitId, 'Cycle chart range', 'r'),
      if (!help && NebulaLayer.supported(theme))
        PaletteEntry(SpaceBackground.id, _layout.space.commandLabel),
      PaletteEntry(
        viewSwitchHitId,
        remote ? 'Local servers' : 'Remote servers',
        'Tab',
      ),
      if (!help)
        for (final button in monitorMenuButtons(
          const WorkspaceModal(),
          remote: remote,
          networks: _groupedLocal || _snapshot.consumerName == 'plugin',
        ))
          if (!button.danger &&
              ![
                WorkspaceModalAction.projects,
                WorkspaceModalAction.connect,
                WorkspaceModalAction.startAll,
                WorkspaceModalAction.stopAll,
              ].contains(workspaceModalActionForId(button.id)))
            PaletteEntry(button.id, button.label),
      if (help && (!checked || _detailMode))
        PaletteEntry(
          '',
          remote ? 'Remote bulk actions' : 'Build and tuning',
          'b',
        ),
      if (!help) const PaletteEntry(shortcutsHitId, 'Keyboard shortcuts', '?'),
    ];
  }

  void _openPalette({bool help = false}) {
    _clearPointer();
    _paletteTarget = _actionTarget();
    _palette = CommandPalette(
      _commands(help: help),
      title: help
          ? 'Shortcuts'
          : _paletteTarget == null
          ? 'Commands'
          : 'Commands / ${_snapshot.displayNameFor(_paletteTarget!)}',
      reference: help,
    );
  }

  Future<MonitorResult?> _dispatchCommand(String id) async {
    // A sweep can remove the focused server or change its eligible actions
    // while the search is open. Never transfer the command to its neighbour.
    if (_paletteTarget != _actionTarget() ||
        !_commands(help: false).any((entry) => entry.id == id)) {
      _showNotice('Selection changed · choose the command again');
      return null;
    }
    final action = instanceModalActionForId(id);
    if (action != null) {
      return _runInstanceAction(action, instance: _paletteTarget);
    }
    final workspace = workspaceModalActionForId(id);
    if (workspace != null) return _runWorkspaceAction(workspace);
    if (id == 'attention') return _handleAction(MonitorAction.attention);
    if (id == 'checked') return _runBulkAction(null);
    return _activateBase(id);
  }

  MonitorResult? _updateAction() {
    final updater = update;
    if (updater == null) return null;
    switch (updater.state) {
      case MonitorUpdateState.available:
        return const MonitorUpdateRequested();
      case MonitorUpdateState.development:
        _showNotice('Development build · update with ./start.sh');
      case MonitorUpdateState.unsupported:
        _showNotice('No release for this platform');
      case MonitorUpdateState.checking:
        _showNotice('Checking for updates');
      default:
        unawaited(
          updater.check().then((_) {
            if (updater.state == MonitorUpdateState.current) {
              _showNotice('Up to date');
            }
            if (updater.state == MonitorUpdateState.failed) {
              _showNotice('Update check failed · u retry');
            }
            _markDirty();
          }),
        );
    }
    return null;
  }

  Future<MonitorResult?> _runQuickAction(MonitorAction action) async {
    final String? target = _actionTarget();
    // The consoles grid is a workspace-level view, not a per-instance
    // command: it opens with or without a selection, and the name is only a
    // hint about which pane to focus. Every other quick action needs a
    // target and does nothing without one.
    if (target == null && action != MonitorAction.consolesGrid) {
      return null;
    }
    if (target != null && _quickOperationBlocked(target, action)) {
      return null;
    }
    if (target != null && action != MonitorAction.consolesGrid) {
      if (_pending(target)) return null;
      final command = MonitorCommand.forKey(action);
      if (command != null) {
        _startCommand(target, command, shortcut: true);
        return null;
      }
    }
    final bool invalidated = await _suspended(
      () => quickAction(target ?? '', action),
    );
    return invalidated ? const MonitorSwitchConsumer() : null;
  }

  bool _instanceOperationBlocked(String instance, InstanceModalAction action) {
    if (_snapshot.view != MonitorView.remote ||
        _snapshot.operationBlockReasonFor(instance) == null) {
      return false;
    }
    return switch (action) {
      InstanceModalAction.start ||
      InstanceModalAction.stop ||
      InstanceModalAction.restart ||
      InstanceModalAction.console => true,
      _ => false,
    };
  }

  bool _quickOperationBlocked(String instance, MonitorAction action) {
    if (_snapshot.view != MonitorView.remote ||
        _snapshot.operationBlockReasonFor(instance) == null) {
      return false;
    }
    return switch (action) {
      MonitorAction.restart ||
      MonitorAction.stop ||
      MonitorAction.kill ||
      MonitorAction.console => true,
      _ => false,
    };
  }

  Future<T> withPromptLayer<T>(Future<T> Function() flow) =>
      PromptLayer.over(_workspaceRows, flow);

  /// Hands the terminal back for [flow] and takes it again afterwards.
  ///
  /// The restore half runs in a `finally`, so a flow that throws still
  /// leaves the screen owned and repainted rather than half-suspended.
  Future<bool> _suspended(Future<void> Function() flow) async {
    final TermIo io = TermIo.instance;
    bool invalidated = false;
    _motion.stop();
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
      _notice = notice?.message;
      _noticeUntil = notice == null
          ? DateTime.fromMillisecondsSinceEpoch(0)
          : DateTime.now().add(_noticeLifetime);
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
