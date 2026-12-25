/// `runtime watch` — the full-screen monitor, and its one-shot snapshot.
///
/// Interactive runs open the same live dashboard as the wizard, with
/// the same flows behind every hand-off: this handler builds the wizard and
/// calls [InteractiveWizard.runMonitor], so the dispatch lives in one place.
/// `--once` is the scriptable half — one sweep, one frame, no terminal
/// required and no escape bytes emitted.
library;

import 'dart:io';

import '../../services/app_context.dart';
import '../../services/interactive_wizard.dart';
import '../../models/consumer_profile.dart';
import '../../services/passthrough_service.dart';
import '../../services/monitor/fleet_feed.dart';
import '../../services/monitor/monitor_frame_util.dart';
import '../../services/monitor/monitor_hitbox.dart';
import '../../services/monitor/monitor_keymap.dart';
import '../../services/monitor/monitor_model.dart';
import '../../services/monitor/workspace_feed.dart';
import '../../utils/terminal/theme.dart';
import '../../utils/user_prompt.dart';

/// Frame geometry for a snapshot with no terminal to measure — wide enough
/// for the full server row and tall enough for the bottom band, so piped
/// output is the same shape everywhere.
const int _snapshotColumns = 100;
const int _snapshotLines = 32;

/// Runs `runtime watch`. With `--once`, prints a single frame to stdout and
/// returns; otherwise opens the live dashboard.
Future<int> handleRuntimeWatch(
  List<String> args, {
  List<String>? automaticUpdateArguments,
}) async {
  if (args.contains('--once')) {
    return _printSnapshot();
  }
  if (!Ui.hasTerminal) {
    // start.sh keeps its own noise on stderr and so does this: stdout stays
    // the frame, whether or not `--once` was the way it was asked for.
    stderr.writeln(
      '[WARN] runtime watch needs an interactive terminal; '
      'printing a single frame instead (see runtime watch --once).',
    );
    return _printSnapshot();
  }

  final InteractiveWizard wizard = InteractiveWizard(
    consumerService: consumerService,
    passthrough: passthroughService,
    links: machineLinks,
    pterodactyl: pterodactylService,
    pterodactylSmb: pterodactylSmbService,
    transfer: pterodactylTransferService,
    requestedConsumer: appContext.requestedConsumer,
    automaticUpdateArguments: automaticUpdateArguments,
  );
  await wizard.runMonitor();
  return 0;
}

/// Sweeps metrics once and writes one plain frame to stdout.
Future<int> _printSnapshot() async {
  final Map<ConsumerProfile, PassthroughService> sources =
      <ConsumerProfile, PassthroughService>{
        for (final ConsumerProfile profile in ConsumerProfile.values)
          profile: PassthroughService(appContext, consumerService)
            ..setConsumerOverride(profile),
      };
  final FleetFeed feed = FleetFeed(
    local: WorkspaceFeed(sources),
    links: machineLinks,
  );
  late final MonitorSnapshot snapshot;
  try {
    await feed.sweep();
    await Future.wait(<Future<void>>[feed.local.loadNetworks(), feed.settle()]);
    snapshot = feed.snapshot();
    if (snapshot.captureError case final String error) {
      stderr.writeln('[ERROR] $error');
      return 1;
    }
  } finally {
    for (final PassthroughService source in sources.values) {
      source.disposeRcon();
    }
  }

  final (int columns, int lines) = _snapshotSize();
  final DateTime now = DateTime.now().toUtc();
  final MonitorFrame frame = buildMonitorFrame(
    snapshot: snapshot,
    selectedIndex: 0,
    frame: 0,
    columns: columns,
    lines: lines,
    theme: _snapshotTheme(),
    range: monitorRanges.first,
    now: now,
    clockNow: now,
  );
  stdout.writeln(frame.rows.join('\n'));
  return 0;
}

/// Geometry for the snapshot: the real terminal when there is one big enough
/// to hold a frame, the default otherwise.
///
/// A snapshot is read by scripts and logs, not by whoever's window happens to
/// be open, so a terminal under the dashboard's minimum falls back to the
/// default rather than emitting the resize placeholder where the data should
/// be. `--once` always produces a data frame.
(int, int) _snapshotSize() {
  if (!stdout.hasTerminal) {
    return (_snapshotColumns, _snapshotLines);
  }
  final int columns = stdout.terminalColumns;
  final int lines = stdout.terminalLines;
  if (columns < monitorMinColumns || lines < monitorMinLines) {
    return (_snapshotColumns, _snapshotLines);
  }
  return (columns, lines);
}

/// A colorless theme for the snapshot, ASCII-only unless the locale says the
/// consumer of this output can render UTF-8. Either way it emits no escape
/// bytes, so the frame stays greppable.
///
/// The charset question is the same one the interactive theme asks, so it is
/// asked in the same place ([detectMonitorGlyphs]); only the color half is
/// overridden here.
MonitorTheme _snapshotTheme() {
  final MonitorGlyphs glyphs = detectMonitorGlyphs(
    env: Platform.environment,
    isTty: stdout.hasTerminal,
  );
  return glyphs.isAscii ? MonitorTheme.plainAscii() : MonitorTheme.plain();
}
