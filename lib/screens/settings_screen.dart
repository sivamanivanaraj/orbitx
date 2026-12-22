import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:aran/screens/scanner_screen.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen>
    with WidgetsBindingObserver {
  static const MethodChannel _overlayChannel = MethodChannel(
    'orbitx/overlay_settings',
  );

  TextEditingController uuidController = TextEditingController();
  bool _canDrawOverlays = false;
  bool _overlaySettingsLoading = true;
  String _overlayLaunchMode = 'prompt';
  String? _overlaySettingsError;

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(_loadUuid());
    if (_isAndroid) _loadOverlaySettings();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    uuidController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_isAndroid && state == AppLifecycleState.resumed) {
      unawaited(_loadOverlaySettings());
    }
  }

  Future<void> _loadOverlaySettings() async {
    try {
      final settings = await _overlayChannel.invokeMapMethod<String, dynamic>(
        'getSettings',
      );
      if (settings == null) {
        throw StateError('Overlay settings are unavailable.');
      }
      if (!mounted) return;
      setState(() {
        _canDrawOverlays = settings['canDrawOverlays'] == true;
        _overlayLaunchMode = settings['launchMode'] == 'automatic'
            ? 'automatic'
            : 'prompt';
        _overlaySettingsError = null;
        _overlaySettingsLoading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _overlaySettingsError = error.toString();
        _overlaySettingsLoading = false;
      });
    }
  }

  Future<void> _requestOverlayPermission() async {
    try {
      await _overlayChannel.invokeMethod<bool>('requestPermission');
    } catch (error) {
      if (!mounted) return;
      setState(() => _overlaySettingsError = error.toString());
    }
  }

  Future<void> _setOverlayLaunchMode(String mode) async {
    try {
      await _overlayChannel.invokeMethod<bool>('setLaunchMode', {'mode': mode});
      if (!mounted) return;
      setState(() {
        _overlayLaunchMode = mode;
        _overlaySettingsError = null;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() => _overlaySettingsError = error.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Settings',
          style: TextStyle(
            color: Color(0xFF191C1E),
            fontSize: 20,
            fontWeight: FontWeight.bold,
          ),
        ),
        actions: [
          IconButton(
            icon: const Icon(
              Icons.question_mark_rounded,
              color: Color(0xFF191C1E),
            ),
            onPressed: () {},
          ),
        ],
      ),
      body: Align(
        alignment: AlignmentGeometry.center,
        child: SizedBox(
          width: MediaQuery.of(context).size.shortestSide * 0.9,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 10, bottom: 10),
                child: TextField(
                  controller: uuidController,
                  readOnly: true,
                  decoration: InputDecoration(
                    labelText: 'UUID',
                    prefixIcon: const Icon(Icons.fingerprint, size: 20),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.refresh, size: 20),
                      onPressed: () {
                        setState(() {
                          uuidController.text = Uuid().v4();
                        });
                      },
                    ),
                  ),
                ),
              ),
              Align(
                alignment: Alignment.bottomRight,
                child: Text(
                  "Generate UUID",
                  style: TextStyle(color: Colors.grey),
                ),
              ),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Color.fromARGB(255, 230, 228, 228),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: QrImageView(
                  data: uuidController.text,
                  version: QrVersions.auto,
                  size: 200.0,
                ),
              ),
              Padding(
                padding: EdgeInsets.all(8.0),
                child: Row(
                  children: const [
                    Expanded(
                      child: Divider(thickness: 1, color: Color(0xFFD5E4F8)),
                    ),
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: 12),
                      child: Text(
                        'OR',
                        style: TextStyle(
                          color: Colors.grey,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    Expanded(
                      child: Divider(thickness: 1, color: Color(0xFFD5E4F8)),
                    ),
                  ],
                ),
              ),
              ElevatedButton(
                onPressed: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(builder: (context) => ScannerView()),
                  );
                },
                style: ElevatedButton.styleFrom(
                  padding: EdgeInsets.symmetric(
                    horizontal: MediaQuery.of(context).size.shortestSide / 8,
                    vertical: 15,
                  ),
                ),
                child: Text("Pair"),
              ),
              if (_isAndroid)
                Card(
                  child: ExpansionTile(
                    leading: const Icon(Icons.open_in_new),
                    title: const Text('Background launch'),
                    subtitle: Text(
                      _overlaySettingsLoading
                          ? 'Checking overlay access...'
                          : _canDrawOverlays
                          ? 'Overlay access granted'
                          : 'Overlay access required',
                    ),
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (!_canDrawOverlays)
                              OutlinedButton.icon(
                                onPressed: _overlaySettingsLoading
                                    ? null
                                    : _requestOverlayPermission,
                                icon: const Icon(Icons.layers_outlined),
                                label: const Text(
                                  'Allow display over other apps',
                                ),
                              ),
                            DropdownButtonFormField<String>(
                              initialValue: _overlayLaunchMode,
                              decoration: const InputDecoration(
                                labelText: 'When a background request arrives',
                              ),
                              items: const [
                                DropdownMenuItem(
                                  value: 'prompt',
                                  child: Text('Ask before opening Aran'),
                                ),
                                DropdownMenuItem(
                                  value: 'automatic',
                                  child: Text('Show loading and open Aran'),
                                ),
                              ],
                              onChanged: _overlaySettingsLoading
                                  ? null
                                  : (mode) {
                                      if (mode != null) {
                                        _setOverlayLaunchMode(mode);
                                      }
                                    },
                            ),
                            const SizedBox(height: 8),
                            const Text(
                              'Automatic launch may be restricted by Android. '
                              'If it cannot open Aran, the request prompt is shown instead.',
                              style: TextStyle(color: Colors.grey),
                            ),
                            if (_overlaySettingsError != null)
                              Padding(
                                padding: const EdgeInsets.only(top: 8),
                                child: Text(
                                  _overlaySettingsError!,
                                  style: const TextStyle(color: Colors.red),
                                ),
                              ),
                            const SizedBox(height: 12),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Text(
                    "Scan the QR code to connect to the device",
                    style: TextStyle(color: Colors.grey),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 20, top: 20),
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Color(0xFF2563EB),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 20,
                      vertical: 15,
                    ),
                    fixedSize: Size(
                      MediaQuery.of(context).size.shortestSide * 0.9,
                      50,
                    ),
                  ),
                  onPressed: () {
                    showConfirmationDialog(context).then((confirmed) {
                      if (confirmed == true) {
                        _setUuid(uuidController.text);
                      } else {
                        // User canceled, do nothing
                      }
                    });
                  },
                  child: Text(
                    "Save & Continue",
                    style: TextStyle(fontSize: 16, color: Colors.white),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _setUuid(String uid) async {
    final sharedPreferences = await SharedPreferences.getInstance();
    await sharedPreferences.setString('uuid', uid);
  }

  Future<void> _loadUuid() async {
    final sharedPreferences = await SharedPreferences.getInstance();

    final storedUuid = sharedPreferences.getString('uuid');

    if (storedUuid != null) {
      if (!mounted) return;
      setState(() {
        uuidController.text = storedUuid;
      });
    } else {
      final uid = const Uuid().v4();
      await sharedPreferences.setString('uuid', uid);

      if (!mounted) return;
      setState(() {
        uuidController.text = uid;
      });
    }
  }

  Future<bool?> showConfirmationDialog(BuildContext context) {
    return showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Are you sure?'),
          content: const Text('This will disconnect all connected devices'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Confirm'),
            ),
          ],
        );
      },
    );
  }
}
