import '../../services/app_context.dart';
import '../../services/interactive_wizard.dart';

Future<void> handleWizard({List<String>? automaticUpdateArguments}) async {
  final wizard = InteractiveWizard(
    consumerService: consumerService,
    passthrough: passthroughService,
    links: machineLinks,
    pterodactyl: pterodactylService,
    pterodactylSmb: pterodactylSmbService,
    transfer: pterodactylTransferService,
    requestedConsumer: appContext.requestedConsumer,
    automaticUpdateArguments: automaticUpdateArguments,
  );
  await wizard.run();
}
