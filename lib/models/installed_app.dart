class InstalledApp {
  const InstalledApp({
    required this.name,
    required this.packageName,
    required this.versionName,
  });

  final String name;
  final String packageName;
  final String versionName;

  factory InstalledApp.fromMap(Map<Object?, Object?> data) {
    final name = data['name'];
    final packageName = data['packageName'];
    final versionName = data['versionName'];
    if (name is! String || packageName is! String || versionName is! String) {
      throw const FormatException('Invalid installed-app metadata.');
    }

    return InstalledApp(
      name: name,
      packageName: packageName,
      versionName: versionName,
    );
  }
}
