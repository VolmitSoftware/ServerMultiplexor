import '../../utils/user_prompt.dart';
import 'pterodactyl_console_protocol.dart';
import 'pterodactyl_transfer_models.dart';
import 'pterodactyl_transfer_service.dart';

enum _RecoveryChoice { resume, restore, discard, leave }

/// Before a Push or Pull, offers to resume, restore, or discard an earlier
/// Push to the same Remote that stopped part-way. Returns true when the
/// caller's own transfer may go ahead.
Future<bool> offerPterodactylTransferRecovery(
  PterodactylTransferService transfer, {
  required String profileId,
  required String serverIdentifier,
  bool pauseOnFailure = true,
}) async {
  final PterodactylIncompleteTransfer? unfinished;
  try {
    unfinished = await Ui.spin(
      'Checking for an unfinished push',
      () => transfer.findIncompleteTransfer(
        profileId: profileId,
        serverIdentifier: serverIdentifier,
      ),
    );
  } on Object catch (error) {
    Ui.warn('Could not check for an unfinished push: ${_plain('$error')}');
    if (pauseOnFailure) await Ui.pause();
    return false;
  }
  if (unfinished == null) return true;
  final PterodactylIncompleteTransfer pending = unfinished;
  final String server = _plain(pending.serverName);
  final String started = pending.startedAt.toLocal().toString().substring(
    0,
    16,
  );
  Ui.warn(
    pending.status == 'rollback_failed'
        ? 'The push to $server on $started failed and its automatic restore '
              'did not verify.'
        : 'The push to $server on $started stopped before it finished.',
  );
  final List<_RecoveryChoice> choices = <_RecoveryChoice>[
    if (pending.canResume) _RecoveryChoice.resume,
    _RecoveryChoice.restore,
    _RecoveryChoice.discard,
    _RecoveryChoice.leave,
  ];
  final int selected = await Ui.choose('Unfinished push to $server', <String>[
    for (final _RecoveryChoice choice in choices)
      switch (choice) {
        _RecoveryChoice.resume =>
          'Resume · finish pushing ${_plain(pending.localInstanceName ?? '')}',
        _RecoveryChoice.restore =>
          'Restore · put back backup ${pending.backupName}',
        _RecoveryChoice.discard => 'Discard · keep $server as it is now',
        _RecoveryChoice.leave => 'Leave it for now',
      },
  ]);
  try {
    switch (choices[selected]) {
      case _RecoveryChoice.resume:
        final PterodactylTransferResult result = await Ui.spin(
          'Resuming push to $server',
          () => transfer.resumeIncompleteTransfer(pending),
        );
        await _finish('Push to $server finished', result.warnings);
        return false;
      case _RecoveryChoice.restore:
        final PterodactylTransferRestoreResult restored = await Ui.spin(
          'Restoring $server from backup ${pending.backupName}',
          () => transfer.restoreIncompleteTransfer(pending),
        );
        Ui.success('$server restored from backup ${pending.backupName}');
        for (final String warning in restored.warnings) {
          Ui.warn(_plain(warning));
        }
        return true;
      case _RecoveryChoice.discard:
        // Without the record, a half-written Remote can no longer be put back.
        if (!await Ui.confirm(
          'Discard the record and keep $server as it is now?',
          destructive: true,
        )) {
          return false;
        }
        final List<String> warnings = await transfer.discardIncompleteTransfer(
          pending,
        );
        Ui.report('Discarded the unfinished push to $server');
        for (final String warning in warnings) {
          Ui.warn(_plain(warning));
        }
        return true;
      case _RecoveryChoice.leave:
        return false;
    }
  } on Object catch (error) {
    Ui.warn(_plain('$error'));
    if (pauseOnFailure) await Ui.pause();
    return false;
  }
}

Future<void> _finish(String summary, List<String> warnings) async {
  if (warnings.isEmpty) {
    Ui.report(summary);
    return;
  }
  Ui.success(summary);
  for (final String warning in warnings) {
    Ui.warn(_plain(warning));
  }
  await Ui.pause();
}

String _plain(String value) => PterodactylConsoleSanitizer.text(
  value,
).replaceAll(RegExp(r'[\r\n\t]'), ' ');
