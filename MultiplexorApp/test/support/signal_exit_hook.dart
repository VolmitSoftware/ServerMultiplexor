import 'dart:io';

import 'package:multiplexor/utils/terminal/term_io.dart';

/// Run by term_io_signal_test.dart: installs the wizard's signal handling
/// plus one exit hook that writes the file named by the only argument.
void main(List<String> args) {
  TermIo.instance.installSignalRestore();
  TermIo.instance.addSignalExitHook(
    () => File(args.single).writeAsStringSync('released'),
  );
  stdout.writeln('ready');
}
