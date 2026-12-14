import 'dart:async';

import '../self_update_release.dart';
import '../self_update_service.dart';

enum MonitorUpdateState {
  unchecked,
  checking,
  current,
  available,
  failed,
  development,
  unsupported,
}

class MonitorUpdate {
  MonitorUpdate(this.service)
    : state = !service.releaseBuild
          ? MonitorUpdateState.development
          : service.platform == null
          ? MonitorUpdateState.unsupported
          : MonitorUpdateState.unchecked;

  final SelfUpdateService service;
  MonitorUpdateState state;
  SelfUpdateRelease? release;
  String? error;

  Completer<bool>? _installGate;
  Future<int?>? _automatic;
  bool _closed = false;

  bool get automaticReady => _installGate != null;

  /// Run the network check in the background. The UI releases its terminal
  /// before allowing an install to write progress and restart the app.
  void startAutomatic(List<String> arguments) {
    _automatic ??= service.automatic(
      arguments,
      readyToInstall: () {
        if (_closed) return Future.value(false);
        _installGate = Completer<bool>();
        return _installGate!.future;
      },
      onError: (message) {
        error = message;
        state = MonitorUpdateState.failed;
      },
    );
  }

  Future<int?> finishAutomatic() async {
    _installGate?.complete(true);
    _installGate = null;
    return await _automatic;
  }

  void close() {
    _closed = true;
    _installGate?.complete(false);
    _installGate = null;
    service.client.close();
  }

  String get label => switch (state) {
    MonitorUpdateState.unchecked => 'u CHECK FOR UPDATE',
    MonitorUpdateState.checking => 'CHECKING UPDATE',
    MonitorUpdateState.current => 'u UP TO DATE',
    MonitorUpdateState.available => 'u UPDATE v${release!.version.text}',
    MonitorUpdateState.failed => 'u RETRY UPDATE',
    MonitorUpdateState.development => 'u DEVELOPMENT BUILD',
    MonitorUpdateState.unsupported => 'u UPDATE UNAVAILABLE',
  };

  Future<void> check() async {
    if (state == MonitorUpdateState.checking ||
        state == MonitorUpdateState.development ||
        state == MonitorUpdateState.unsupported) {
      return;
    }
    state = MonitorUpdateState.checking;
    error = null;
    try {
      release = await service.check();
      state = release == null
          ? MonitorUpdateState.current
          : MonitorUpdateState.available;
    } catch (failure) {
      release = null;
      error = failure.toString();
      state = MonitorUpdateState.failed;
    }
  }
}
