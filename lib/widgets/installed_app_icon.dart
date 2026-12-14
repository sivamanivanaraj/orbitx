import 'package:flutter/material.dart';
import 'package:orbitx/services/installed_apps_service.dart';

class InstalledAppIcon extends StatelessWidget {
  const InstalledAppIcon({
    required this.packageName,
    this.size = 32,
    super.key,
  });

  final String packageName;
  final double size;

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
      future: InstalledAppsService.getIcon(packageName),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Icon(Icons.broken_image_outlined, size: size);
        }
        final icon = snapshot.data;
        if (icon == null) {
          return SizedBox(
            width: size,
            height: size,
            child: snapshot.connectionState == ConnectionState.waiting
                ? const Padding(
                    padding: EdgeInsets.all(8),
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(Icons.apps, size: size),
          );
        }
        return Image.memory(
          icon,
          width: size,
          height: size,
          cacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).round(),
          fit: BoxFit.contain,
        );
      },
    );
  }
}
