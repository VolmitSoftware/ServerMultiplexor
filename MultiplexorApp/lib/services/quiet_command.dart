import '../utils/process_runner.dart';
import '../utils/user_prompt.dart';
import 'passthrough_service.dart';

/// Runs commands from a flow without writing to the terminal under it.
extension QuietCommand on PassthroughService {
  /// Runs [args] behind a small working dialog. Success leaves [done] for the
  /// menu or dashboard the flow returns to; a failure shows its error and
  /// waits for a key. Returns whether the command succeeded.
  Future<bool> quiet(
    List<String> args, {
    required String doing,
    required String done,
  }) async {
    final CapturedResult result = await Ui.spin(doing, () => capture(args));
    if (result.success) {
      Ui.report(done);
      return true;
    }
    await showFailure(result);
    return false;
  }

  /// Runs [args] for its output and shows that until a key press.
  Future<void> show(List<String> args, {required String doing}) async {
    final CapturedResult result = await Ui.spin(doing, () => capture(args));
    if (!result.success) return showFailure(result);
    Ui.contextLine(result.stdout.trimRight());
    await Ui.pause();
  }
}

/// What a captured command printed about its failure.
String failureText(CapturedResult result) {
  final String output = result.stderr.trim().isEmpty
      ? result.stdout.trim()
      : result.stderr.trim();
  return output.isEmpty
      ? 'The command failed with exit code ${result.exitCode}.'
      : output.replaceAll(RegExp(r'^\[ERROR\] ', multiLine: true), '');
}

/// Shows why a captured command failed and waits for a key.
Future<void> showFailure(CapturedResult result) async {
  Ui.error(failureText(result));
  await Ui.pause();
}
