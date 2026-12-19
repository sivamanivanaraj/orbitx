import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:orbitx/dto/packet_dto.dart';
import 'package:orbitx/ipc/IPC_helper.dart';
import 'package:orbitx/services/installed_apps_service.dart';
import 'package:orbitx/services/socket_service.dart';
import 'package:flutter_tts/flutter_tts.dart';

FlutterTts flutterTts = FlutterTts();

class ActionService {
  static Map<String, Function(List<String>)> availableActions = {
    "connect": (List<String> parts) async {
      if (parts[0] == 'termux') {
        debugPrint("Starting Termux\n\n\n");
        bool running = await service.connect('127.0.0.1', 54321);
        if (running) {
          return true;
        } else {
          await InstalledAppsService.launch("com.termux").then(
            (value) => {
              Timer(const Duration(seconds: 1000), () {
                service.connect('127.0.0.1', 54321);
                InstalledAppsService.launch('com.shiva2232.orbitx');
              }),
            },
          );
        }
        return true;
      } else {
        debugPrint("Starting Termux\n\n\n");
        InstalledAppsService.launch(parts[0]);
      }
    },
    "run": (List<String> parts) {
      debugPrint("Starting ${parts[0]}\n\n\n");
      InstalledAppsService.launch(parts[0]);
      return Future.value(true);
    },
    "say": (List<String> parts) async {
      flutterTts.speak(parts.join(" "));
      await flutterTts.setSharedInstance(true);
      return true;
    },
    "snd": (List<String> parts) {
      String safeGet(List<String> list, int index) {
        return index < list.length ? list[index] : '';
      }

      List<String> message = parts.join(' ').split(':');
      Packet packet = Packet(
        command: safeGet(message, 0),
        success: safeGet(message, 1),
        failure: safeGet(message, 2),
        output: '',
        callback: safeGet(message, 3),
        error: safeGet(message, 4),
      );
      service.send(packet);
      return Future.value(true);
    },
  };

  static Future<bool> start(String command, context) async {
    final parts = command.split(' ');
    if (ActionService.availableActions[parts[0]] != null) {
      final bool status = await availableActions[parts[0]]?.call(
        parts.sublist(1),
      );
      return status;
    } else {
      try {
        final String output;
        final int exitCode;
        var statusMessage = '';
        if (Platform.isAndroid) {
          final service = await connectCobraApi();
          final result = await service.executeShellCommand(command);
          output = result['output'] as String? ?? '';
          exitCode = result['exit_code'] as int? ?? -1;
          if (result['timed_out'] == true) {
            statusMessage += '\n[command timed out]';
          }
          if (result['truncated'] == true) {
            statusMessage += '\n[output truncated]';
          }
        } else {
          final value = await Process.run(
            parts[0],
            parts.sublist(1),
            runInShell: true,
          );
          output = value.stdout.toString();
          exitCode = value.exitCode;
        }
        if (Platform.isAndroid && exitCode != 0) {
          statusMessage += '\n[exit code $exitCode]';
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '$output$statusMessage',
              style: const TextStyle(color: Colors.white),
            ),
            duration: const Duration(seconds: 1),
          ),
        );

        return !Platform.isAndroid || exitCode == 0;
      } catch (error) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              error.toString(),
              style: const TextStyle(color: Colors.white),
            ),
            duration: const Duration(seconds: 1),
          ),
        );

        return false;
      }
    }
  }
}
