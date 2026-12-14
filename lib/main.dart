import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:orbitx/app.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  runApp(const OrbitXApp());
}
