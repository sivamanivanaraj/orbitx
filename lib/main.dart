import 'dart:async';

import 'package:flutter/material.dart';
import 'package:aran/app.dart';
import 'package:aran/services/tts_ipc_service.dart';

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
