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
        scope: RemoteBulkTargetScope.all,
      )
      .where(
        (PterodactylFleetSample sample) =>
            action != RemoteBulkAction.restart ||
            sample.resources?.currentState == 'running',
      )
      .toList(growable: false);
}

extension _SelectionWizard on InteractiveWizard {
  Future<void> _monitorSelectionAction(
    List<String> instances,
    InstanceBulkAction? requested,
    MonitorSnapshot snapshot, {
    PterodactylProfile? remoteProfile,
  }) async {
    // Freeze the scope before a picker or confirmation can yield to telemetry.
    final List<String> targets = List<String>.unmodifiable(instances.toSet());
    if (targets.isEmpty) return;
    final InstanceBulkAction action =
        requested ??
        await menuSelect<InstanceBulkAction>(
          'Actions for ${targets.length} selected servers',
          <MenuEntry<InstanceBulkAction>>[
            const MenuEntry<InstanceBulkAction>(
              'Start selected',
              value: InstanceBulkAction.start,
              shortcut: 's',
            ),
            const MenuEntry<InstanceBulkAction>(
              'Stop selected',
              value: InstanceBulkAction.stop,
              shortcut: 't',
            ),
            const MenuEntry<InstanceBulkAction>(
              'Restart selected',
              value: InstanceBulkAction.restart,
              shortcut: 'r',
            ),
            MenuEntry<InstanceBulkAction>(
              'Delete selected',
              value: InstanceBulkAction.delete,
              shortcut: 'd',
              labelColor: Ui.theme.danger,
            ),
          ],
        );
    if (snapshot.view == MonitorView.remote) {
      if (remoteProfile == null) {
        throw StateError('The selected remote profile is no longer available.');
      }
      final RemoteBulkAction remoteAction = switch (action) {
        InstanceBulkAction.start => RemoteBulkAction.start,
        InstanceBulkAction.stop => RemoteBulkAction.stop,
        InstanceBulkAction.restart => RemoteBulkAction.restart,
        InstanceBulkAction.delete => RemoteBulkAction.delete,
      };
      await _runRemoteBulkAction(
        remoteAction,
        null,
        checkedIdentifiers: targets,
        checkedProfile: remoteProfile,
      );
      return;
    }
    if (action == InstanceBulkAction.delete) {
      final message = await _localSelection(targets, action, snapshot);
      if (message != null) Ui.report(message);
      return;
    }
    final label = switch (action) {
      InstanceBulkAction.start => MonitorCommand.start.label,
      InstanceBulkAction.stop => MonitorCommand.stop.label,
      InstanceBulkAction.restart => MonitorCommand.restart.label,
      InstanceBulkAction.delete => throw StateError(
        'Deletion requires confirmation',
      ),
    };
    _localOperations.startBatch(
      {
        for (final id in targets)
          id: monitorBulkEligible(snapshot, id, action) ? label : 'CHECKING',
      },
      (narrow) async => (await _localSelection(
        targets,
        action,
        snapshot,
        onEligible: (ids) => narrow({for (final id in ids) id: label}),
      ))!,
    );
  }

  Future<String?> _localSelection(
    List<String> targets,
    InstanceBulkAction action,
    MonitorSnapshot snapshot, {
    void Function(Iterable<String>)? onEligible,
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
        (eligible) => onEligible?.call([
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

  /// One plan across every platform the selection spans: a single
  /// confirmation for deletes, then each platform's bulk command.
  Future<String?> _runLocalSelectionAction(
    Map<ConsumerProfile, List<String>> grouped,
    InstanceBulkAction action,
    Map<ConsumerProfile, PassthroughService> sources,
    void Function(Map<ConsumerProfile, List<String>>) onEligible,
  ) async {
    Future<Map<ConsumerProfile, Map<String, _InstanceRow>>> readRows() async =>
        <ConsumerProfile, Map<String, _InstanceRow>>{
          for (final ConsumerProfile profile in grouped.keys)
            profile: <String, _InstanceRow>{
              for (final _InstanceRow row in await _loadInstanceRows(
                source: sources[profile],
              ))
                row.name: row,
            },
        };
    final rows = action == InstanceBulkAction.delete
        ? await Ui.shielded(readRows)
        : await readRows();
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
    if (action == InstanceBulkAction.delete) {
      Ui.appHeader('DELETE SELECTED', <String>[
        for (final ConsumerProfile profile in eligible.keys)
          '${profile.shortName} ${eligible[profile]!.length}',
      ]);
      for (final ConsumerProfile profile in eligible.keys) {
        for (final String name in eligible[profile]!) {
          Ui.keyValue(
            name,
            '${profile.shortName} · ${rows[profile]![name]!.state.name}',
          );
        }
      }
      for (final String line in skipped) {
        Ui.note('skip $line');
      }
      if (!await Ui.confirm(
        'Delete $count ${count == 1 ? 'server' : 'servers'} and their data?',
        destructive: true,
      )) {
        return null;
      }
    }
    final failures = <String>[];
    for (final profile in eligible.keys) {
      final names = eligible[profile]!;
      final args = ['instance', 'bulk', action.name, ...names];
      if (action == InstanceBulkAction.delete) {
        final code = await Ui.shielded(
          () => sources[profile]!.run([
            ...args,
            '--confirm',
            instanceBulkDeleteToken(names),
          ]),
        );
        if (code != 0) failures.add(profile.shortName);
      } else {
        final result = await sources[profile]!.capture(args);
        if (!result.success) {
          failures.add('${profile.shortName} · ${_commandError(result)}');
        }
      }
    }
    if (failures.isNotEmpty && action == InstanceBulkAction.delete) {
      await Ui.pause();
      return null;
    }
    if (failures.isNotEmpty) throw StateError(failures.join(' · '));
    return instanceBulkOutcome(action, count, skipped: skipped.length);
  }
}
