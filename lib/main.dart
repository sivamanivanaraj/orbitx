import 'dart:async';

import 'package:flutter/material.dart';
import 'package:orbitx/app.dart';
import 'package:orbitx/services/tts_ipc_service.dart';

late final AppLifecycleListener _appLifecycleListener;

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
