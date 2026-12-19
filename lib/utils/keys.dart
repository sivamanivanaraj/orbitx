import 'dart:async';
import 'package:orbitx/ipc/IPC_helper.dart';
import 'package:orbitx/utils/device_info.dart';

class KeyUtils {
  String _deviceName = '';
  final bool isHost;
  String? _uuid;

  KeyUtils(this.isHost) {
    _initDeviceName();
  }

  Future<void> _initDeviceName() async {
    _deviceName = await DeviceService.getDeviceName();
  }

  Future<bool> init() async {
    return true;
  }

  /// Starts the VPN. The role is normalized to 'master' or 'slave'
  /// to match the native engine's expectations.
  Future<void> startVPN(
    String uuid, {
    String secret = "orbitx_p2p_default_secret",
  }) async {
    _uuid = uuid;
    if (_deviceName.isEmpty) {
      await _initDeviceName();
    }

    try {
      await invokeCobraApiAndroid<Object?>(
        'requestPermission',
        arguments: {
          'pairingHash': _uuid,
          'role': isHost ? 'master' : 'slave',
          'deviceName': _deviceName,
          'presharedSecret': secret,
        },
        timeout: const Duration(minutes: 5, seconds: 10),
      );
    } on CobraException catch (error) {
      print("VPN Start Error: ${error.message}");
    }
  }

  Future<void> rerun() async {
    if (_uuid != null) {
      await startVPN(_uuid!);
    }
  }

  Future<bool> pair(String uuid) async {
    _uuid = uuid;
    await startVPN(uuid);
    return true;
  }

  Future<void> destroy() async {
    try {
      await invokeCobraApiAndroid<Object?>('stopService');
    } on CobraException catch (error) {
      print("VPN Stop Error: ${error.message}");
    }
  }
}
