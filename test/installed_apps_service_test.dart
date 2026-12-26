import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:aran/services/installed_apps_service.dart';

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
                'packageName': 'com.sivamaniv.aran',
                'versionName': '1.0',
              },
            ],
            'isInstalled' =>
              (call.arguments as Map<Object?, Object?>)['packageName'] ==
              'com.sivamaniv.cobra',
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

  test('checks for installed packages directly', () async {
    final installed = await InstalledAppsService.isInstalled(
      'com.sivamaniv.cobra',
    );
    final missing = await InstalledAppsService.isInstalled('missing.package');

    expect(installed, isTrue);
    expect(missing, isFalse);
    expect(calls.map((call) => call.method), ['isInstalled', 'isInstalled']);
    expect(calls.first.arguments, {'packageName': 'com.sivamaniv.cobra'});
  });

  test('loads each requested icon once and reuses the bounded cache', () async {
    final first = await InstalledAppsService.getIcon('com.orbitx.lazy-test');
    final second = await InstalledAppsService.getIcon('com.orbitx.lazy-test');

    expect(first, Uint8List.fromList([1, 2, 3]));
    expect(second, same(first));
    expect(calls.map((call) => call.method), ['getIcon']);
  });
}
