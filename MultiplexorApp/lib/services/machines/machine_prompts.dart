import '../../utils/user_prompt.dart';
import 'machine_setup.dart';

/// Shows a setup with the prompts of the dashboard or the terminal.
final class PromptSetupView implements MachineSetupView {
  /// Whether something was said that has to be read before a menu covers it.
  bool warned = false;

  @override
  Future<bool> confirm(String question) async {
    if (Ui.hasTerminal) return Ui.confirm(question);
    Ui.warn('Not answered without a terminal: $question');
    return false;
  }

  @override
  Future<T> step<T>(String doing, Future<T> Function() work) {
    if (!Ui.hasTerminal) Ui.note(doing);
    return Ui.spin(doing, work);
  }

  @override
  void warn(String message) {
    warned = true;
    Ui.warn(message);
  }
}
