part of 'interactive_wizard.dart';

/// The Machines section of the workspace menu and the menu of a heading.
extension _WizardMachines on InteractiveWizard {
  Future<void> _machineAction(MachineAction action, String id) async {
    if (action == MachineAction.add) return _addMachine();
    final Machine machine = links.store.require(id);
    switch (action) {
      case MachineAction.add:
        return;
      case MachineAction.connect:
        links.connection(machine).retryNow();
        await _fleet?.refresh(id);
      case MachineAction.check:
        await _checkMachine(machine);
      case MachineAction.update:
        final PromptSetupView view = PromptSetupView();
        await MachineSetup(links, view).update(machine);
        if (view.warned) await Ui.pause();
        await _fleet?.refresh(id);
        Ui.report('${machine.name} runs this Multiplexor');
      case MachineAction.rename:
        final String name = await Ui.input(
          'Name',
          initialValue: machine.name,
          validator: (String value) => _machineNameProblem(value, id) == null,
          validationMessage: 'Not a free name',
        );
        links.store.save(machine.copyWith(name: name));
        Ui.report('${machine.name} is now $name');
      case MachineAction.remove:
        if (!await Ui.confirm(
          'Remove ${machine.name}? Its servers stay there.',
          destructive: true,
        )) {
          return;
        }
        await links.forget(id);
        links.store.remove(id);
        Ui.report('Removed ${machine.name}');
    }
  }

  /// Asks where the server [name] goes and copies it in the background.
  Future<void> _copyToMachine(String name) async {
    final ConsumerProfile profile = _activeConsumer();
    final ServerId from = ServerId(profile, name, machine: _machine?.id);
    final List<Machine?> places = <Machine?>[
      if (_machine != null) null,
      for (final Machine machine in links.machines)
        if (machine.id != _machine?.id) machine,
    ];
    String label(Machine? place) => place?.name ?? thisMachineName;
    final Machine? to = places.length == 1
        ? places.single
        : places[await Ui.choose('Copy $name to', places.map(label).toList())];
    final String target = await PromptLayer.at(
      label(to),
      () => LocalServerFlows(
        _commandsFor(profile, machine: to?.id),
      ).unusedName('Name on ${label(to)}', <String>[name, '$name-copy']),
    );

    final ServerCopier copier = ServerCopier(
      links,
      NativeCommandService(
        context: passthrough.context,
        consumerService: consumerService,
      ),
    );
    _localOperations.startBatch(<String, String>{'$from': 'COPYING'}, (
      void Function(Map<String, String>) narrow,
    ) async {
      int shown = -1;
      try {
        final CopiedServer copied = await copier.copy(
          from,
          to: to?.id ?? localMachine,
          name: target,
          onProgress: (CopyProgress progress) {
            final int percent = (progress.fraction * 100).floor();
            if (percent == shown) return;
            shown = percent;
            narrow(<String, String>{'$from': 'COPYING $percent%'});
          },
        );
        if (to != null) await _fleet?.refresh(to.id);
        return <String>[
          'Copied $name to ${label(to)}'
              '${copied.name == name ? '' : ' as ${copied.name}'}, '
              'port ${copied.port}',
          ?copied.warning,
        ].join(' · ');
      } on CopyStopped {
        return 'Stopped copying $name · Copy it again to continue';
      }
    }, stop: copier.stop);
  }

  Future<void> _addMachine() async {
    final MachineAddress login = Machine.parseLogin(
      await Ui.input(
        'SSH login (user@host)',
        validator: (String value) => Machine.parseLogin(value) != null,
        validationMessage: 'Use a host, a host alias or user@host:port',
      ),
    )!;
    final String host = login.target.substring(
      login.target.lastIndexOf('@') + 1,
    );
    final String name = await Ui.input(
      'Name',
      initialValue: _machineNameProblem(host, null) == null ? host : '',
      validator: (String value) => _machineNameProblem(value, null) == null,
      validationMessage: 'Not a free name',
    );
    final PromptSetupView view = PromptSetupView();
    try {
      final Machine machine = await MachineSetup(links, view).add(name, login);
      if (view.warned) await Ui.pause();
      Ui.report('Added ${machine.name}');
    } on MachineSetupCancelled {
      return;
    }
  }

  String? _machineNameProblem(String name, String? own) =>
      Machine.problemWithName(name) ??
      (links.machines.any(
            (Machine item) =>
                item.id != own && item.name.toLowerCase() == name.toLowerCase(),
          )
          ? 'A machine named $name already exists.'
          : null);

  Future<void> _checkMachine(Machine machine) async {
    final List<MachineCheck> checks = await Ui.spin(
      'Checking ${machine.name}',
      () => checkMachine(links, machine),
    );
    Ui.appHeader(machine.name, <String>[machine.target]);
    for (final MachineCheck check in checks) {
      switch (check.level) {
        case MachineCheckLevel.pass:
          Ui.success(check.text);
        case MachineCheckLevel.warn:
          Ui.warn(check.text);
        case MachineCheckLevel.fail:
          Ui.error(check.text);
      }
    }
    await Ui.pause();
  }
}
