import 'package:orbitx/ipc/IPC_helper.dart';

class FrpService {
  /// Starts FRP Server with TOML configuration string
  static Future<String> startFrps(String configContent) async {
    try {
      final result = await invokeCobraApiAndroid<String>(
        'startFrps',
        arguments: {'config': configContent},
      );
      return result ?? "Success";
    } on CobraException catch (error) {
      throw 'Failed to start FRPS: ${error.message}';
    }
  }

  /// Starts FRP Client with TOML configuration string
  static Future<String> startFrpc(String configContent) async {
    try {
      final result = await invokeCobraApiAndroid<String>(
        'startFrpc',
        arguments: {'config': configContent},
      );
      return result ?? "Success";
    } on CobraException catch (error) {
      throw 'Failed to start FRPC: ${error.message}';
    }
  }

  static Future<String> stopFrps() async {
    try {
      await invokeCobraApiAndroid<String>('stopFrps');
      return "Success";
    } on CobraException catch (error) {
      throw 'Failed to stop FRPS: ${error.message}';
    }
  }

  static Future<String> stopFrpc() async {
    try {
      await invokeCobraApiAndroid<String>('stopFrpc');
      return "Success";
    } on CobraException catch (error) {
      throw 'Failed to stop FRPC: ${error.message}';
    }
  }

  static Future<bool> isFrpsRunning() async {
    try {
      return await invokeCobraApiAndroid<bool>('isFrpsRunning') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> isFrpcRunning() async {
    try {
      return await invokeCobraApiAndroid<bool>('isFrpcRunning') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> checkPort(int port) async {
    try {
      return await invokeCobraApiAndroid<bool>(
            'checkPort',
            arguments: {'port': port},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }
}
