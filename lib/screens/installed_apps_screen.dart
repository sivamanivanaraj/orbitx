import 'package:flutter/material.dart';
import 'package:orbitx/models/installed_app.dart';
import 'package:orbitx/services/installed_apps_service.dart';
import 'package:orbitx/widgets/installed_app_icon.dart';

class InstalledAppsScreen extends StatefulWidget {
  const InstalledAppsScreen({super.key});

  @override
  State<InstalledAppsScreen> createState() => _InstalledAppsScreenState();
}

class _InstalledAppsScreenState extends State<InstalledAppsScreen> {
  List<_InstalledAppEntry> _apps = [];
  List<_InstalledAppEntry> _filteredApps = [];
  Object? _loadError;

  @override
  void initState() {
    super.initState();
    _loadApps();
  }

  Future<void> _loadApps() async {
    try {
      final apps = await InstalledAppsService.getApps();
      final entries =
          apps
              .map(
                (app) => _InstalledAppEntry(
                  app: app,
                  normalizedName: app.name.toLowerCase(),
                ),
              )
              .toList()
            ..sort((a, b) => a.normalizedName.compareTo(b.normalizedName));

      if (!mounted) return;
      setState(() {
        _apps = entries;
        _filteredApps = entries;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _loadError = error);
    }
  }

  void _filterApps(String query) {
    final normalizedQuery = query.toLowerCase();
    setState(() {
      _filteredApps = normalizedQuery.isEmpty
          ? _apps
          : _apps
                .where(
                  (entry) => entry.normalizedName.contains(normalizedQuery),
                )
                .toList(growable: false);
    });
  }

  Future<void> _showAppActions(InstalledApp app) async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          app.name,
          style: const TextStyle(color: Color.fromRGBO(0, 255, 65, 1)),
        ),
        backgroundColor: const Color.fromRGBO(13, 26, 16, 1),
        content: Text(
          'Package: ${app.packageName}',
          style: const TextStyle(color: Color.fromRGBO(0, 255, 65, 1)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text(
              'Close',
              style: const TextStyle(color: Color.fromRGBO(0, 255, 65, 1)),
            ),
          ),
          TextButton(
            onPressed: () {
              InstalledAppsService.uninstall(app.packageName);
              Navigator.pop(context);
            },
            child: const Text(
              'Uninstall',
              style: const TextStyle(color: Color.fromRGBO(0, 255, 65, 1)),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color.fromRGBO(5, 8, 5, 0.95),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Padding(
            padding: EdgeInsetsGeometry.only(
              top: MediaQuery.paddingOf(context).top,
            ),
          ),
          Container(
            color: const Color.fromRGBO(5, 8, 5, 0.95),
            padding: const EdgeInsets.all(5),
            child: TextField(
              onChanged: _filterApps,
              style: const TextStyle(
                color: Color.fromRGBO(0, 255, 65, 1),
              ), // Optional: makes typed text green too
              cursorColor: const Color.fromRGBO(
                0,
                255,
                65,
                1,
              ), // Optional: makes cursor green
              decoration: const InputDecoration(
                hintText: 'Search apps',
                hintStyle: TextStyle(color: Color.fromRGBO(0, 100, 20, 1)),
                enabledBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: Color.fromRGBO(0, 255, 65, 0.55)),
                ),
                focusedBorder: UnderlineInputBorder(
                  borderSide: BorderSide(
                    color: Color.fromRGBO(0, 255, 65, 0.55),
                    width: 2.0,
                  ),
                ),
              ),
            ),
          ),
          Expanded(
            child: _loadError != null
                ? Center(child: Text('Failed to load apps: $_loadError'))
                : ListView.builder(
                    padding: EdgeInsets.zero,
                    itemCount: _filteredApps.length,
                    itemBuilder: (context, index) {
                      final app = _filteredApps[index].app;
                      return Material(
                        color: const Color.fromRGBO(5, 8, 5, 0.95),
                        child: ListTile(
                          key: ValueKey(app.packageName),
                          onTap: () =>
                              InstalledAppsService.launch(app.packageName),
                          onLongPress: () => _showAppActions(app),
                          leading: InstalledAppIcon(
                            packageName: app.packageName,
                          ),
                          subtitle: Text(
                            app.packageName,
                            style: const TextStyle(
                              color: Color.fromRGBO(0, 255, 65, 1),
                            ),
                          ),
                          title: Text(
                            app.name,
                            style: const TextStyle(
                              color: Color.fromRGBO(0, 255, 65, 1),
                            ),
                          ),
                          trailing: Text(
                            app.versionName,
                            style: const TextStyle(
                              color: Color.fromRGBO(0, 255, 65, 1),
                            ),
                          ),
                          tileColor: const Color.fromRGBO(5, 8, 5, 1),
                          hoverColor: const Color.fromARGB(134, 35, 53, 88),
                          titleAlignment: ListTileTitleAlignment.center,
                          style: ListTileStyle.list,
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _InstalledAppEntry {
  const _InstalledAppEntry({required this.app, required this.normalizedName});

  final InstalledApp app;
  final String normalizedName;
}
