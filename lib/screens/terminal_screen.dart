import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_pty/flutter_pty.dart';
import 'package:orbitx/widgets/painter.dart';
import 'package:xterm/xterm.dart';

bool get isDesktop {
  if (kIsWeb) return false;
  return [
    TargetPlatform.windows,
    TargetPlatform.linux,
    TargetPlatform.macOS,
  ].contains(defaultTargetPlatform);
}

class Xterm extends StatefulWidget {
  const Xterm({super.key});

  @override
  // ignore: library_private_types_in_public_api
  _XtermState createState() => _XtermState();
}

class _XtermState extends State<Xterm> with SingleTickerProviderStateMixin {
  static const _androidHomeDirectory =
      '/data/data/com.shiva2232.orbitx/files/home';
  static const _androidShellConfig = r'''
. /system/etc/mkshrc
PS1='$(case "$PWD" in "$HOME") printf "~";; "$HOME"/*) printf "~%s" "${PWD#"$HOME"}";; *) printf "%s" "$PWD";; esac) \$ '
''';

  late final AnimationController _controller;
  late final String _homeDirectory;

  final terminal = Terminal(maxLines: 10000);

  final terminalController = TerminalController();

  late final Pty pty;

  Map<String, String> _environment = {};

  @override
  void initState() {
    super.initState();
    _environment = Map<String, String>.from(Platform.environment);
    _environment['TERM'] = 'xterm-256color';
    _homeDirectory = Platform.isAndroid
        ? _androidHomeDirectory
        : Platform.environment['HOME'] ?? Directory.current.path;
    _environment['HOME'] = _homeDirectory;
    if (Platform.isAndroid) {
      _environment['PWD'] = _homeDirectory;
      _environment['ENV'] = '$_homeDirectory/.orbitx-mkshrc';
    }
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 6),
    )..repeat();
    WidgetsBinding.instance.endOfFrame.then((_) async {
      if (!mounted) return;
      await _createHomeDirectory();
      if (mounted) _startPty();
    });
  }

  Future<void> _createHomeDirectory() async {
    final homeDir = Directory(_homeDirectory);
    if (!await homeDir.exists()) {
      await homeDir.create(recursive: true);
    }
    if (Platform.isAndroid) {
      await File('$_homeDirectory/.orbitx-mkshrc').writeAsString(
        _androidShellConfig,
      );
    }
  }

  void _startPty() {
    pty = Pty.start(
      shell,
      columns: terminal.viewWidth,
      rows: terminal.viewHeight,
      environment: _environment,
      workingDirectory: _homeDirectory,
    );

    pty.output
        .cast<List<int>>()
        .transform(Utf8Decoder())
        .listen(terminal.write);

    pty.exitCode.then((code) {
      terminal.write('the process exited with exit code $code');
    });

    terminal.onOutput = (data) {
      pty.write(const Utf8Encoder().convert(data));
    };

    terminal.onResize = (w, h, pw, ph) {
      pty.resize(h, w);
    };
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
  resizeToAvoidBottomInset: false,
  backgroundColor: const Color(0xFF030712),
      // backgroundColor: Colors.transparent,
      body: SafeArea(
        child: Stack(
          alignment: Alignment.center,
          fit: StackFit.expand,
          children: [
            SizedBox.expand(
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, child) {
                  return CustomPaint(
                    painter: ElectronOrbitPainter(progress: _controller.value),
                    child: const SizedBox.expand(),
                  );
                },
              ),
            ),
            TerminalView(
              terminal,
              controller: terminalController,
              autofocus: true,
              backgroundOpacity: 0.7,
              textStyle: const TerminalStyle(
                fontFamily: 'monospace',
                fontSize: 14,
              ),
              theme: TerminalTheme(
                cursor: const Color(0xFF00F5FF),
                selection: const Color(0x8000F5FF),
                foreground: const Color(0xFFE6FFFF),
                background: const Color(0xFF050A14),
                black: const Color(0xFF07111F),
                white: const Color(0xFFE6FFFF),
                red: const Color(0xFFFF2A6D),
                green: const Color(0xFF00FF9C),
                yellow: const Color(0xFFFFF500),
                blue: const Color(0xFF00A8FF),
                magenta: const Color(0xFFFF00FF),
                cyan: const Color(0xFF00F5FF),
                brightBlack: const Color(0xFF23344D),
                brightRed: const Color(0xFFFF5C8A),
                brightGreen: const Color(0xFF44FFB1),
                brightYellow: const Color(0xFFFFF878),
                brightBlue: const Color(0xFF66C7FF),
                brightMagenta: const Color(0xFFFF66FF),
                brightCyan: const Color(0xFF66FAFF),
                brightWhite: const Color(0xFFF5FFFF),
                searchHitBackground: const Color(0xFFFF00FF),
                searchHitBackgroundCurrent: const Color(0xFFFFF500),
                searchHitForeground: const Color(0xFF050A14),
              ),
              onSecondaryTapDown: (details, offset) async {
                final selection = terminalController.selection;
                if (selection != null) {
                  final text = terminal.buffer.getText(selection);
                  terminalController.clearSelection();
                  await Clipboard.setData(ClipboardData(text: text));
                } else {
                  final data = await Clipboard.getData('text/plain');
                  final text = data?.text;
                  if (text != null) {
                    terminal.paste(text);
                  }
                }
              },
            ),
          ],
        ),
      ),
    );
  }
}

String get shell {
  if (Platform.isMacOS || Platform.isLinux) {
    return Platform.environment['SHELL'] ?? 'bash';
  }

  if (Platform.isWindows) {
    return 'cmd.exe';
  }

  return 'sh';
}
