import 'dart:convert';
import 'dart:io';

import 'package:flutter_pty/flutter_pty.dart';

Future<String> startIpc() async {
  if (Platform.isWindows) return '';

  final path = '${Directory.systemTemp.path}/orbitx.sock';
  final file = File(path);
  if (file.existsSync()) file.deleteSync(); // leftover from last run

  final server = await ServerSocket.bind(
    InternetAddress(path, type: InternetAddressType.unix),
    0,
  );

  server.listen((client) {
    client
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          print("IPC: $line");
          client.writeln('hello world\n');
        });
  });
  return path;
}

class IPCHelper {
  final String _androidHomeDirectory =
      '/data/data/com.shiva2232.orbitx/files/home';
  IPCHelper();
  Future<Pty> start(
    String path,
    Map<String, String> environment, {
    int columns = 1,
    int rows = 1,
  }) async {
    environment = Map<String, String>.from(environment);
    environment['TERM'] = 'xterm-256color';
    String homeDirectory = Platform.isAndroid
        ? _androidHomeDirectory
        : Platform.environment['HOME'] ?? Directory.current.path;
    environment['HOME'] = homeDirectory;
    if (Platform.isAndroid) {
      environment['PWD'] = homeDirectory;
      environment['ENV'] = '$homeDirectory/.orbitx-mkshrc';
    }
    final sock = await startIpc();
    if (sock.isNotEmpty) {
      environment['COBRA_SOCK'] = sock;
    }
    final p = Pty.start(
      path,
      environment: environment,
      workingDirectory: homeDirectory,
      columns: columns,
      rows: rows,
    );
    return p;
  }
}

IPCHelper ipcHelper = IPCHelper();
