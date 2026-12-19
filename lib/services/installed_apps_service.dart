import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:orbitx/ipc/IPC_helper.dart';
import 'package:orbitx/models/installed_app.dart';

class InstalledAppsService {
  InstalledAppsService._();

  static const int _maxCachedIcons = 64;

  static final LinkedHashMap<String, Uint8List> _iconCache =
      LinkedHashMap<String, Uint8List>();
  static final Map<String, Future<Uint8List?>> _pendingIcons = {};

  static Future<List<InstalledApp>> getApps() async {
    final entries = await invokeCobraApiInstalledApps<List<dynamic>>('getApps');
    if (entries == null) {
      throw const FormatException('Android returned no app metadata.');
    }

    return entries
        .map((entry) {
          if (entry is! Map<Object?, Object?>) {
            throw const FormatException(
              'Android returned invalid app metadata.',
            );
          }
          return InstalledApp.fromMap(entry);
        })
        .toList(growable: false);
  }

  static Future<Uint8List?> getIcon(String packageName) {
    final cachedIcon = _iconCache.remove(packageName);
    if (cachedIcon != null) {
      _iconCache[packageName] = cachedIcon;
      return Future.value(cachedIcon);
    }

    return _pendingIcons
        .putIfAbsent(packageName, () async {
          final service = await connectCobraApi();
          final response = await service.invokeInstalledApps(
            operation: 'getIcon',
            arguments: {'packageName': packageName},
          );
          final encoded = response['result_base64'];
          if (encoded != null && encoded is! String) {
            throw const FormatException(
              'Android returned an invalid app icon.',
            );
          }
          final icon = encoded == null
              ? null
              : Uint8List.fromList(base64Decode(encoded as String));
          if (icon != null) {
            _iconCache[packageName] = icon;
            if (_iconCache.length > _maxCachedIcons) {
              _iconCache.remove(_iconCache.keys.first);
            }
          }
          return icon;
        })
        .whenComplete(() => _pendingIcons.remove(packageName));
  }

  static Future<bool> launch(String packageName) async {
    return await invokeCobraApiInstalledApps<bool>(
          'launch',
          arguments: {'packageName': packageName},
        ) ??
        false;
  }

  static Future<bool> uninstall(String packageName) async {
    return await invokeCobraApiInstalledApps<bool>(
          'uninstall',
          arguments: {'packageName': packageName},
        ) ??
        false;
  }
}
