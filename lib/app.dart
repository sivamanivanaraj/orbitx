import 'package:flutter/material.dart';
import 'package:orbitx/screens/home_screen.dart';
import 'package:orbitx/screens/lock_screen.dart';

class OrbitXApp extends StatelessWidget {
  const OrbitXApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Orbit X',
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
