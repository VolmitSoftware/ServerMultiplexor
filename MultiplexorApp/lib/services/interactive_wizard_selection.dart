part of 'interactive_wizard.dart';

/// The checked list is an explicit scope, never a shorthand for the fleet.
/// Missing identities abort before any operation; unavailable ones are skipped.
List<PterodactylFleetSample> remoteCheckedBulkTargets({
  required List<PterodactylFleetSample> fleet,
  required List<String> checkedIdentifiers,
  required RemoteBulkAction action,
}) {
  if (checkedIdentifiers.isEmpty) {
    throw ArgumentError('Select at least one server.');
  }
  final Map<String, PterodactylFleetSample> byId =
      <String, PterodactylFleetSample>{
        for (final PterodactylFleetSample sample in fleet)
          sample.server.identifier: sample,
      };
  final Set<String> checked = checkedIdentifiers.toSet();
  final List<String> missing = checked
      .where((String id) => !byId.containsKey(id))
      .toList();
  if (missing.isNotEmpty) {
    throw StateError(
      'Selected remote servers are no longer available: ${missing.join(', ')}. Refresh and select again.',
    );
  }
  return remoteBulkTargets(
        fleet: checked.map((String id) => byId[id]!),
        action: action,
      )
      .where(
        (PterodactylFleetSample sample) =>
            action != RemoteBulkAction.restart ||
            sample.resources?.currentState == 'running',
      )
      .toList(growable: false);
}

extension _SelectionWizard on InteractiveWizard {
  /// Runs [action] on remote servers: power in the background, a reinstall or
  /// delete here, after its typed confirmation.
  Future<void> _remoteBulkAction(
    PterodactylProfile? profile,
    List<String> instances,
    InstanceBulkAction action,
  ) async {
    if (profile == null) throw StateError('Remote panel unavailable');
    final RemoteBulkAction remote = switch (action) {
      InstanceBulkAction.start => RemoteBulkAction.start,
      InstanceBulkAction.stop => RemoteBulkAction.stop,
      InstanceBulkAction.restart => RemoteBulkAction.restart,
      InstanceBulkAction.forceStop => RemoteBulkAction.kill,
      InstanceBulkAction.delete => RemoteBulkAction.delete,
      InstanceBulkAction.reinstall => RemoteBulkAction.reinstall,
      InstanceBulkAction.backup => throw StateError(
        'Only local servers are backed up',
      ),
    };
    final PterodactylPowerSignal? signal = switch (remote) {
      RemoteBulkAction.start => PterodactylPowerSignal.start,
      RemoteBulkAction.stop => PterodactylPowerSignal.stop,
      RemoteBulkAction.restart => PterodactylPowerSignal.restart,
      RemoteBulkAction.kill => PterodactylPowerSignal.kill,
      _ => null,
    };
    if (signal == null) {
      return _runRemoteBulkAction(profile, remote, instances);
    }
    _remoteOperations.putIfAbsent(profile.id, MonitorOperations.new).startBatch(
      <String, String>{for (final String id in instances) id: action.progress},
      (void Function(Map<String, String>) narrow) async {
        // The reading on screen can be a poll old; the panel has the last word.
        final List<String> targets = <String>[
          for (final PterodactylFleetSample sample in remoteCheckedBulkTargets(
            fleet: await pterodactyl.captureFleet(profile.id),
            checkedIdentifiers: instances,
            action: remote,
          ))
            sample.server.identifier,
        ];
        narrow(<String, String>{
          for (final String id in targets) id: action.progress,
        });
        final int skipped = instances.length - targets.length;
        if (targets.isEmpty) {
          return instanceBulkOutcome(action, 0, skipped: skipped);
        }
        final PterodactylBulkResult result = await pterodactyl.bulkPower(
          profileId: profile.id,
          serverIdentifiers: targets,
          signal: signal,
        );
        final String outcome = instanceBulkOutcome(
          action,
          result.succeededCount,
          skipped: skipped,
        );
        if (result.isSuccess) return outcome;
        throw StateError(
          <String>[
            if (result.succeededCount > 0) outcome,
            for (final PterodactylBulkItemResult item in result.items)
              if (!item.succeeded)
                '${_safeRemoteText(item.name)}: '
                    '${_safeRemoteText(item.error ?? 'no answer')}',
          ].join(' · '),
        );
      },
    );
  }

  /// Runs [action] on local servers in the background.
  Future<void> _localBulkAction(
    List<String> instances,
    InstanceBulkAction action,
    MonitorSnapshot snapshot,
  ) async {
    _localOperations.startBatch(
      <String, String>{for (final String id in instances) id: action.progress},
      (void Function(Map<String, String>) narrow) => _localSelection(
        instances,
        action,
        snapshot,
        onEligible: (Iterable<String> ids) => narrow(<String, String>{
          for (final String id in ids) id: action.progress,
        }),
      ),
    );
  }

  Future<String> _localSelection(
    List<String> targets,
    InstanceBulkAction action,
    MonitorSnapshot snapshot, {
    required void Function(Iterable<String>) onEligible,
  }) async {
    final identifiers = <(ConsumerProfile, String), String>{};
    final Map<ConsumerProfile, List<String>> grouped =
        <ConsumerProfile, List<String>>{};
    for (final String identifier in targets) {
      if (!snapshot.instances.contains(identifier)) {
        throw StateError('A selected server is no longer available.');
      }
      final (ConsumerProfile, String)? target = localMonitorTarget(identifier);
      final ConsumerProfile profile =
          target?.$1 ?? snapshot.consumerFor(identifier);
      identifiers[(profile, target?.$2 ?? identifier)] = identifier;
      grouped
          .putIfAbsent(profile, () => <String>[])
          .add(target?.$2 ?? identifier);
    }
    final Map<ConsumerProfile, PassthroughService> sources =
        <ConsumerProfile, PassthroughService>{
          for (final ConsumerProfile profile in grouped.keys)
            profile: _commandsForConsumer(profile),
        };
    try {
      return await _runLocalSelectionAction(
        grouped,
        action,
        sources,
        (eligible) => onEligible([
          for (final entry in eligible.entries)
            for (final name in entry.value) identifiers[(entry.key, name)]!,
        ]),
      );
    } finally {
      for (final PassthroughService source in sources.values) {
        source.disposeRcon();
      }
    }
  }

  /// One plan across every platform the selection spans, then each platform's
  /// bulk command.
  Future<String> _runLocalSelectionAction(
    Map<ConsumerProfile, List<String>> grouped,
    InstanceBulkAction action,
    Map<ConsumerProfile, PassthroughService> sources,
    void Function(Map<ConsumerProfile, List<String>>) onEligible,
  ) async {
    final Map<ConsumerProfile, Map<String, _InstanceRow>> rows =
        <ConsumerProfile, Map<String, _InstanceRow>>{
          for (final ConsumerProfile profile in grouped.keys)
            profile: <String, _InstanceRow>{
              for (final _InstanceRow row in await _loadInstanceRows(
                source: sources[profile],
              ))
                row.name: row,
            },
        };
    final Map<ConsumerProfile, List<String>> eligible =
        <ConsumerProfile, List<String>>{};
    final List<String> skipped = <String>[];
    for (final ConsumerProfile profile in grouped.keys) {
      for (final String name in grouped[profile]!) {
        final _InstanceRow? row = rows[profile]![name];
        if (row == null) {
          throw StateError(
            '${profile.shortName}/$name is no longer available. Refresh and select again.',
          );
        }
        final String? reason = instanceBulkSkipReason(
          action,
          row.state,
          locked: row.locked,
        );
        if (reason == null) {
          eligible.putIfAbsent(profile, () => <String>[]).add(name);
        } else {
          skipped.add('${profile.shortName}/$name: $reason');
        }
      }
    }
    onEligible(eligible);
    final int count = eligible.values.fold(
      0,
      (int total, List<String> names) => total + names.length,
    );
    if (count == 0) {
      return instanceBulkOutcome(action, 0, skipped: skipped.length);
    }
    final failures = <String>[];
    for (final profile in eligible.keys) {
      final names = eligible[profile]!;
      final result = await sources[profile]!.capture(<String>[
        'instance',
        'bulk',
        action.command,
        ...names,
        if (action == InstanceBulkAction.delete) ...<String>[
          '--confirm',
          instanceBulkDeleteToken(names),
        ],
      ]);
      if (!result.success) {
        failures.add('${profile.shortName} · ${_commandError(result)}');
      }
    }
    if (failures.isNotEmpty) throw StateError(failures.join(' · '));
    return instanceBulkOutcome(action, count, skipped: skipped.length);
  }
}
