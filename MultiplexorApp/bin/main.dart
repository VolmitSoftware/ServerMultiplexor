import 'dart:io';

import 'package:fast_log/fast_log.dart';

import 'package:multiplexor/cli/command_help.dart';
import 'package:multiplexor/cli/global_options.dart';
import 'package:multiplexor/cli/runner.dart';
import 'package:multiplexor/services/app_context.dart';
import 'package:multiplexor/services/machines/machine_ssh.dart';
import 'package:multiplexor/services/self_update_installer.dart';
import 'package:multiplexor/services/self_update_release.dart';
import 'package:multiplexor/services/self_update_service.dart';
import 'package:multiplexor/services/self_update_settings.dart';

void main(List<String> arguments) {
  runWithTerminalGuard(() => _run(arguments));
}

Future<void> _run(List<String> arguments) async {
  final int? helperCode = await runSelfUpdateHelper(arguments);
  if (helperCode != null) {
    exit(helperCode);
  }
  final GlobalOptions parsed;
  try {
    parsed = GlobalOptions.parse(arguments);
  } on FormatException catch (error) {
    stderr.writeln('[ERROR] ${error.message}');
    exit(2);
  }
  final List<String> normalizedArgs = parsed.args;
  if (parsed.machine == null &&
      normalizedArgs.length == 2 &&
      normalizedArgs.first == 'exec') {
    return _run(<String>[
      if (parsed.root != null) ...<String>['--root', parsed.root!],
      ...MachineSsh.decodeArguments(normalizedArgs.last),
    ]);
  }

  if (parsed.verbose) {
    lDebugMode = true;
    stdout.writeln('[debug] args=${parsed.args.join(' ')}');
    stdout.writeln('[debug] normalized=${normalizedArgs.join(' ')}');
  }

  if (parsed.machine == null && isCliHelpRequest(normalizedArgs)) {
    final code = printCliHelpForArgs(normalizedArgs);
    if (code != 0) {
      exit(code);
    }
    return;
  }

  if (parsed.machine == null && isCliVersionRequest(normalizedArgs)) {
    printCliVersion();
    return;
  }

  final bool updateCommand =
      parsed.machine == null &&
      normalizedArgs.isNotEmpty &&
      normalizedArgs.first == 'update';
  final bool releaseBuild =
      multiplexorReleaseBuild && isRunningCompiledExecutable();
  final bool automaticUpdate =
      releaseBuild &&
      parsed.machine == null &&
      opensUpdateDashboard(normalizedArgs) &&
      stdin.hasTerminal &&
      stdout.hasTerminal &&
      Platform.environment['MULTIPLEXOR_NO_UPDATE'] != '1';
  if (updateCommand) {
    GithubUpdateClient? client;
    try {
      client = GithubUpdateClient();
      final String executable = File(
        Platform.resolvedExecutable,
      ).resolveSymbolicLinksSync();
      final SelfUpdateService updater = SelfUpdateService(
        currentVersion: UpdateVersion.parse(multiplexorVersion),
        executablePath: executable,
        releaseBuild: releaseBuild,
        platform: UpdatePlatform.current(),
        store: SelfUpdateStore(SelfUpdateStore.defaultDirectory(), executable),
        client: client,
      );
      exitCode = await updater.command(normalizedArgs.sublist(1));
      if (updater.exitRequired) exit(exitCode);
      return;
    } catch (error) {
      stderr.writeln('[update] $error');
      exitCode = error is FormatException ? 2 : 1;
      return;
    } finally {
      client?.close();
    }
  }

  try {
    initializeAppContext(
      requestedConsumer: parsed.consumer,
      verbose: parsed.verbose,
      rootOverride: parsed.root,
    );
  } on Exception catch (e) {
    stderr.writeln('[ERROR] $e');
    exit(2);
  }

  final code = await runCli(
    normalizedArgs,
    automaticUpdateArguments: automaticUpdate ? arguments : null,
    machine: parsed.machine,
  );
  if (code != 0) {
    exit(code);
  }
}
