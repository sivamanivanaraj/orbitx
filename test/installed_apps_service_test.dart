import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orbitx/services/installed_apps_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('orbitx/installed_apps');
  final calls = <MethodCall>[];

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return switch (call.method) {
            'getApps' => [
              {
                'name': 'Orbit X',
                'packageName': 'com.shiva2232.orbitx',
                'versionName': '1.0',
              },
            ],
            'getIcon' => Uint8List.fromList([1, 2, 3]),
            _ => null,
          };
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('loads app metadata without requesting icons', () async {
    final apps = await InstalledAppsService.getApps();

    expect(apps.single.name, 'Orbit X');
    expect(calls.map((call) => call.method), ['getApps']);
  });

  test('loads each requested icon once and reuses the bounded cache', () async {
    final first = await InstalledAppsService.getIcon('com.orbitx.lazy-test');
    final second = await InstalledAppsService.getIcon('com.orbitx.lazy-test');

    expect(first, Uint8List.fromList([1, 2, 3]));
    expect(second, same(first));
    expect(calls.map((call) => call.method), ['getIcon']);
  });
}
