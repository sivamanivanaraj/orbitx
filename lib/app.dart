import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:orbitx/screens/home_screen.dart';
import 'package:orbitx/screens/lock_screen.dart';

class OrbitXApp extends StatelessWidget {
  const OrbitXApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Orbit X',
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: const SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: Brightness.light,
          statusBarBrightness: Brightness.dark,
          systemNavigationBarColor: Color(0xFF030712),
          systemNavigationBarDividerColor: Colors.transparent,
          systemNavigationBarIconBrightness: Brightness.light,
        ),
        child: child ?? const SizedBox.shrink(),
      ),
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepPurple),
      ),
      initialRoute: WidgetsBinding.instance.platformDispatcher.defaultRouteName,
      routes: {
        '/': (context) => const MyHomePage(title: 'Orbit X'),
        '/lockscreen': (context) => const LockScreenPage(),
      },
    );
  }
}
