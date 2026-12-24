part of 'native_command_service.dart';

/// Typing into a running server without attaching to it.
extension _NativeConsoleCommands on NativeCommandService {
  /// Hands [command] to the console of [instance] as if it were typed there.
  Future<void> _runtimeCommand(
    ConsumerProfile profile,
    String instance,
    String command,
    _NativeIoBuffer io,
  ) async {
    _validateSimpleName(instance, label: 'instance');
    if (!_instanceExists(profile, instance)) {
      throw _NativeCommandException('Instance not found: $instance', 2);
    }
    final String line = command.trim();
    if (line.isEmpty || line.codeUnits.any((int unit) => unit < 0x20)) {
      throw _NativeCommandException('A command is one line of text', 2);
    }
    if (!await _runtimeRunning(profile, instance, fresh: true)) {
      throw _NativeCommandException('$instance is not running', 1);
    }
    final bool sent = !Platform.isWindows
        ? await _tmuxType(_tmuxSessionName(profile, instance), line)
        : _instanceIsVelocity(profile, instance)
        ? await _runtimeProxyCommand(profile, instance, line) != null
        : await _instanceSendRconCommand(profile, instance, line);
    if (!sent) {
      throw _NativeCommandException('$instance did not take the command', 1);
    }
    io.write('[OK] Sent to $instance: $line');
  }

  /// Types [line] into [session] and presses Enter.
  Future<bool> _tmuxType(String session, String line) async {
    final String target = _tmuxTarget(session);
    Future<bool> keys(List<String> arguments) async =>
        (await _runProcess('tmux', <String>[
          'send-keys',
          '-t',
          target,
          ...arguments,
        ])).exitCode ==
        0;
    // Copy mode (left by mouse-wheel scrollback) swallows typed keys, and a
    // half-typed line would prefix the command. Not being in copy mode makes
    // the cancel fail, which is fine.
    await keys(<String>['-X', 'cancel']);
    await keys(<String>['C-u']);
    return await keys(<String>['-l', '--', line]) &&
        await keys(<String>['Enter']);
  }
}
