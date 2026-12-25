import 'dart:async';
import 'dart:io';

import '../services/app_context.dart';
import '../services/projects/project_build_service.dart';
import '../services/projects/project_dashboard.dart';
import '../utils/terminal/term_io.dart';
import '../utils/user_prompt.dart' show PromptBackNavigation;
import 'command_help.dart';
import 'local_command.dart';
import 'handlers/machine_handler.dart';
import 'handlers/monitor_handler.dart';
import 'handlers/remote_handler.dart';
import 'handlers/serve_handler.dart';
import 'handlers/wizard_handler.dart';

/// Exit status for a failure nothing handled, matching the Dart VM's own.
const int unhandledFailureExitCode = 255;

/// Exit status after Escape or Ctrl-C in a prompt, matching an interrupt.
const int cancelledExitCode = 130;

/// Runs [body] so that a failure nothing else handled, including one thrown
/// by an unawaited future, first hands the terminal back: raw mode, mouse
/// reporting and the alternate screen otherwise outlive the process. The
/// failure is then reported and the process exits nonzero.
void runWithTerminalGuard(
  Future<void> Function() body, {
  void Function() restore = _restoreTerminal,
  void Function(String message) report = _reportToStderr,
  void Function(int code) exitWith = exit,
}) {
  bool failed = false;
  runZonedGuarded<Future<void>>(body, (Object error, StackTrace stack) {
    if (failed) return;
    failed = true;
    try {
      restore();
    } catch (_) {
      // Report the original failure even when the terminal is gone.
    }
    report('[ERROR] $error');
    report('$stack');
    exitWith(unhandledFailureExitCode);
  });
}

void _restoreTerminal() => TermIo.instance.restoreTerminal();

void _reportToStderr(String message) => stderr.writeln(message);

Future<int> runCli(
  List<String> args, {
  List<String>? automaticUpdateArguments,
  String? machine,
}) async {
  try {
    if (machine != null) return await runOnMachine(machine, args);
    if (args.firstOrNull == 'serve') return await handleServe();
    if (isCliHelpRequest(args)) return printCliHelpForArgs(args);
    if (isCliVersionRequest(args)) {
      printCliVersion();
      return 0;
    }
    if (args.isEmpty || (args.length == 1 && args.first == 'wizard')) {
      await handleWizard(automaticUpdateArguments: automaticUpdateArguments);
      return 0;
    }
    if (args.first == 'remote' || args.first == 'ptero') {
      return await handleRemote(args.sublist(1));
    }
    final LocalCommand command = LocalCommand.parse(args);
    if (command.arguments.first == 'machine') {
      return await handleMachine(command.arguments.sublist(1));
    }
    if (command.arguments.take(2).join(' ') == 'projects dashboard') {
      await ProjectDashboard(
        service: ProjectBuildService(rootDirectory: appContext.rootDir),
      ).run();
      return 0;
    }
    if (command.arguments.take(2).join(' ') == 'runtime watch') {
      return await handleRuntimeWatch(
        command.arguments.sublist(2),
        automaticUpdateArguments: automaticUpdateArguments,
      );
    }
    return await passthroughService.run(command.arguments);
  } on PromptBackNavigation {
    TermIo.instance.restoreTerminal();
    return cancelledExitCode;
  } on FormatException catch (error) {
    TermIo.instance.restoreTerminal();
    stderr.writeln('[ERROR] ${error.message}');
    return 2;
  } on ProcessException catch (error) {
    TermIo.instance.restoreTerminal();
    stderr.writeln('[ERROR] ${error.message}');
    return error.errorCode == 0 ? 1 : error.errorCode;
  } catch (error) {
    // A dashboard that died mid-frame still owns the terminal.
    TermIo.instance.restoreTerminal();
    stderr.writeln('[ERROR] $error');
    return 1;
  } finally {
    await machineLinks.close();
    passthroughService.disposeRcon();
  }
}
