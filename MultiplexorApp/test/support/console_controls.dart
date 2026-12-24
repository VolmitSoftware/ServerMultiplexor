import 'package:multiplexor/services/monitor/console_log.dart';
import 'package:multiplexor/services/monitor/console_view.dart';
import 'package:multiplexor/services/monitor/monitor_console_pane.dart';
import 'package:multiplexor/services/monitor/monitor_model.dart';
import 'package:multiplexor/services/monitor/monitor_prompt.dart';

/// A dashboard showing a console that printed [lines].
MonitorControls consoleControls(List<String> lines, {bool focused = false}) =>
    MonitorControls(
      prompt: MonitorPrompt(),
      console: ConsolePane(
        view: ConsoleView(console: ConsoleLog.live()..append(lines)),
        focused: focused,
      ),
    );
