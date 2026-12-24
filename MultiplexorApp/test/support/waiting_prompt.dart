import 'dart:io';

import 'package:multiplexor/utils/user_prompt.dart';

/// Run by term_io_signal_test.dart inside a terminal: waits at a prompt after
/// writing its process id to the file named by the only argument.
Future<void> main(List<String> args) async {
  TermIo.instance.installSignalRestore();
  File(args.single).writeAsStringSync('$pid');
  while (true) {
    await Ui.pause();
  }
}
