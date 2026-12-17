import 'dart:async';

import 'package:flutter/material.dart';
import 'package:orbitx/app.dart';
import 'package:orbitx/services/tts_ipc_service.dart';

late final AppLifecycleListener _appLifecycleListener;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final ttsIpc = TtsIpcService();
  unawaited(ttsIpc.start());
  _appLifecycleListener = AppLifecycleListener(
    onDetach: () {
      unawaited(ttsIpc.dispose());
      _appLifecycleListener.dispose();
    },
  );
  runApp(const OrbitXApp());
}
