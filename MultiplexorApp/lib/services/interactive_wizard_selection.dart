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
    final Map<_Workspace, List<String>> grouped = <_Workspace, List<String>>{};
    for (final String identifier in targets) {
      if (!snapshot.instances.contains(identifier)) {
        throw StateError('A selected server is no longer available.');
      }
      final ServerId server =
          ServerId.tryParse(identifier) ??
          ServerId(snapshot.consumerFor(identifier), identifier);
      grouped
          .putIfAbsent((
            machine: server.machine,
            profile: server.profile,
          ), () => <String>[])
          .add(server.name);
    }
    final Map<_Workspace, ServerCommands> sources =
        <_Workspace, ServerCommands>{
          for (final _Workspace place in grouped.keys)
            place: _commandsFor(place.profile, machine: place.machine),
        };
    try {
      return await _runLocalSelectionAction(
        grouped,
        action,
        sources,
        onEligible,
      );
    } finally {
      for (final ServerCommands source in sources.values) {
        source.disposeRcon();
      }
      await Future.wait(<Future<void>>[
        for (final String machine
            in grouped.keys
                .map((_Workspace place) => place.machine)
                .nonNulls
                .toSet())
          ?_fleet?.refresh(machine),
      ]);
    }
  }

  /// Plans every platform of every machine before anything changes, then runs
  /// each one's bulk command. A machine that cannot be reached fails alone.
  Future<String> _runLocalSelectionAction(
    Map<_Workspace, List<String>> grouped,
    InstanceBulkAction action,
    Map<_Workspace, ServerCommands> sources,
    void Function(Iterable<String> ids) onEligible,
  ) async {
    final Map<_Workspace, List<String>> eligible = <_Workspace, List<String>>{};
    final List<String> failures = <String>[];
    int skipped = 0;
    for (final MapEntry<_Workspace, List<String>> group in grouped.entries) {
      final CapturedResult states = await sources[group.key]!.capture(
        const <String>['runtime', 'states'],
      );
      if (!states.success) {
        if (group.key.machine == null) throw StateError(_commandError(states));
        failures.add('${_nameOf(group.key)} · ${_commandError(states)}');
        continue;
      }
      final Map<String, _InstanceRow> rows = <String, _InstanceRow>{
        for (final _InstanceRow row in _parseInstanceRows(states.stdout))
          row.name: row,
      };
      for (final String name in group.value) {
        final _InstanceRow? row = rows[name];
        if (row == null) {
          throw StateError(
            '${ServerId(group.key.profile, name, machine: group.key.machine)} '
            'is no longer available. Refresh and select again.',
          );
        }
        if (instanceBulkSkipReason(action, row.state, locked: row.locked) ==
            null) {
          eligible.putIfAbsent(group.key, () => <String>[]).add(name);
        } else {
          skipped++;
        }
      }
    }
    onEligible(<String>[
      for (final MapEntry<_Workspace, List<String>> group in eligible.entries)
        for (final String name in group.value)
          '${ServerId(group.key.profile, name, machine: group.key.machine)}',
    ]);
    int done = 0;
    Future<void> run(_Workspace place) async {
      final List<String> names = eligible[place]!;
      final CapturedResult result = await sources[place]!.capture(<String>[
        'instance',
        'bulk',
        action.command,
        ...names,
        if (action == InstanceBulkAction.delete) ...<String>[
          '--confirm',
          instanceBulkDeleteToken(names),
        ],
      ]);
      if (result.success) {
        done += names.length;
      } else {
        failures.add('${_nameOf(place)} · ${_commandError(result)}');
      }
    }

    await Future.wait(<Future<void>>[
      for (final String? machine
          in eligible.keys.map((_Workspace place) => place.machine).toSet())
        () async {
          for (final _Workspace place in eligible.keys.toList()) {
            if (place.machine == machine) await run(place);
          }
        }(),
    ]);
    if (failures.isNotEmpty) throw StateError(failures.join(' · '));
    return instanceBulkOutcome(action, done, skipped: skipped);
  }

  String _nameOf(_Workspace place) => <String>[
    if (place.machine case final String machine)
      links.store.require(machine).name,
    place.profile.shortName,
  ].join(' ');
}

/// The servers of one platform on one machine, null for this computer.
typedef _Workspace = ({String? machine, ConsumerProfile profile});
