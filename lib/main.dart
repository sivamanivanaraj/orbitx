import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:aran/app.dart';
import 'package:aran/ipc/IPC_helper.dart';
import 'package:aran/ipc/ghost_ipc.dart';
import 'package:aran/services/tts_ipc_service.dart';

late final AppLifecycleListener _appLifecycleListener;

@pragma('vm:entry-point')
Future<void> aranBackgroundMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  cobraApiService.packets.listen((packet) {
    if (packet.type != GipMessage.systemEvent) return;
    try {
      if (packet.json()['event'] == 'inbox_drained') {
        unawaited(_stopAranBackgroundRuntime());
      }
    } catch (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'Aran background packet runtime',
        ),
      );
    }
  });
  await ttsIpcService.start();
}

Future<void> _stopAranBackgroundRuntime() async {
  await ttsIpcService.dispose();
  const channel = MethodChannel('orbitx/background');
  await channel.invokeMethod<void>('stop');
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  unawaited(ttsIpcService.start());
  _appLifecycleListener = AppLifecycleListener(
    onDetach: () {
      unawaited(ttsIpcService.dispose());
      _appLifecycleListener.dispose();
    },
  );
  runApp(const OrbitXApp());
}
