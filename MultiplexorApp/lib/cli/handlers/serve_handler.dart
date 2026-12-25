import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import '../../models/consumer_profile.dart';
import '../../services/app_context.dart';
import '../../services/machines/machine_delivery.dart';
import '../../services/machines/machine_server.dart';
import '../../services/machines/machine_tools.dart';
import '../../services/machines/server_copy_ends.dart';
import '../../services/native_command_service.dart';
import '../../services/passthrough_service.dart';

/// Answers another Multiplexor on stdin and stdout until it hangs up.
Future<int> handleServe() async {
  final Stdin input = stdin;
  final Stdout output = stdout;
  output.done.ignore();
  stderr.done.ignore();
  PassthroughService commandsFor(ConsumerProfile profile) =>
      PassthroughService(appContext, consumerService)
        ..setConsumerOverride(profile);
  final MachineServer server = MachineServer(
    consumers: consumerService,
    commandsFor: commandsFor,
    handlers: <String, MachineHandler>{
      ...MachineTools(appContext, commandsFor).handlers,
      ...machineDeliveryHandlers(appContext),
      ...serverCopyHandlers(
        NativeCommandService(
          context: appContext,
          consumerService: consumerService,
        ),
      ),
    },
  );
  // Commands that print or ask directly would break into the messages.
  await IOOverrides.runZoned<Future<void>>(
    () => server.serve(input, (Uint8List bytes) => output.add(bytes)),
    stdin: () => const _NoInput(),
    stdout: () => stderr,
  );
  await output
      .flush()
      .timeout(const Duration(seconds: 1), onTimeout: () {})
      .catchError((Object _) {});
  // Pooled handles would keep a finished connection alive.
  exit(0);
}

/// A terminal nobody types on.
final class _NoInput extends Stream<List<int>> implements Stdin {
  const _NoInput();

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => const Stream<List<int>>.empty().listen(onData, onDone: onDone);

  @override
  bool get hasTerminal => false;

  @override
  int readByteSync() => -1;

  @override
  String? readLineSync({Object? encoding, bool retainNewlines = false}) => null;

  @override
  Object? noSuchMethod(Invocation invocation) =>
      throw const StdinException('No terminal');
}
