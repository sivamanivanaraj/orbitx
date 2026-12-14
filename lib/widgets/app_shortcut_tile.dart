import 'package:flutter/material.dart';
import 'package:orbitx/models/installed_app.dart';
import 'package:orbitx/widgets/installed_app_icon.dart';

class AppShortcutTile extends StatelessWidget {
  const AppShortcutTile({
    super.key,
    required this.app,
    required this.onPressed,
    required this.onLongPress,
  });

  final InstalledApp app;
  final VoidCallback onPressed;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: Colors.transparent,
            iconSize: 32,
            padding: EdgeInsets.zero,
            elevation: 5,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          icon: InstalledAppIcon(packageName: app.packageName, size: 32),
          label: const Text(''),
          onPressed: onPressed,
          onLongPress: onLongPress,
        ),
        Text(
          app.name,
          style: const TextStyle(
            fontSize: 10,
            color: Colors.white,
            overflow: TextOverflow.ellipsis,
          ),
          textAlign: TextAlign.center,
        ),
      ],
    );
  }
}
