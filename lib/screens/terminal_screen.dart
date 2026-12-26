import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:aran/components/animations/tiles.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:aran/ipc/IPC_helper.dart';
import 'package:aran/services/tts_ipc_service.dart';
import 'package:aran/widgets/painter.dart';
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
  const Xterm({super.key, this.onActivateMode});

  final ValueChanged<String>? onActivateMode;

  @override
  // ignore: library_private_types_in_public_api
  _XtermState createState() => _XtermState();
}

class _XtermState extends State<Xterm> with SingleTickerProviderStateMixin {
  static const _aiSnapDuration = Duration(milliseconds: 3500);
  static const _aiTerminalHideDelay = Duration(milliseconds: 4000);

  late final AnimationController _controller;
  late final String _homeDirectory;
  Timer? _aiTerminalHideTimer;
  bool _aiModeActive = false;
  bool _terminalVisible = true;
  StreamSubscription<Uint8List>? _cobraOutputSubscription;
  StreamSubscription<int>? _cobraExitSubscription;
  StreamSubscription<Object>? _cobraErrorSubscription;
  CobraService? _cobraService;
  PtySession? _cobraSession;

  final terminal = Terminal(maxLines: 10000);

  final terminalController = TerminalController();
  late final _ActivateCommandInput _activateCommandInput =
      _ActivateCommandInput(terminal: terminal, onMode: _handleActivateMode);

  @override
  void initState() {
    super.initState();
    _homeDirectory = Platform.isAndroid
        ? '/data/data/com.sivamaniv.aran/files/home'
        : Platform.environment['HOME'] ?? Directory.current.path;
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 6),
    )..repeat();
    WidgetsBinding.instance.endOfFrame.then((_) async {
      if (!mounted) return;
      if (Platform.isAndroid) {
        _startAndroidPty();
      } else {
        await _createHomeDirectory();
        if (mounted) _startLocalPty();
      }
    });
  }

  Future<void> _createHomeDirectory() async {
    final homeDir = Directory(_homeDirectory);
    if (!await homeDir.exists()) {
      await homeDir.create(recursive: true);
    }
  }

  void _handleActivateMode(String mode) {
    if (mode == 'ai' && !_aiModeActive) {
      setState(() {
        _aiModeActive = true;
      });
      _aiTerminalHideTimer = Timer(_aiTerminalHideDelay, () {
        if (!mounted) return;
        setState(() {
          _terminalVisible = false;
        });
      });
    }

    final callback = widget.onActivateMode;
    if (callback != null) {
      callback(mode);
    } else if (mode != 'ai') {
      terminal.write('$mode\r\n');
    }
  }

  Future<void> _startAndroidPty() async {
    try {
      final service = await connectCobraApi();
      _cobraService = service;
      _cobraErrorSubscription = service.errors.listen((error) {
        if (mounted) {
          terminal.write('\r\nCobra API error: $error\r\n');
        }
      });
      final session = await service.openPty(
        shell: '/system/bin/sh',
        columns: terminal.viewWidth > 0 ? terminal.viewWidth : 80,
        rows: terminal.viewHeight > 0 ? terminal.viewHeight : 25,
      );
      if (!mounted) {
        await service.closePty(session.streamId);
        return;
      }
      _cobraSession = session;
      _cobraOutputSubscription = session.output.listen(
        (bytes) => terminal.write(utf8.decode(bytes, allowMalformed: true)),
        onError: (Object error) {
          if (mounted) terminal.write('\r\nCobra API output error: $error\r\n');
        },
      );
      _cobraExitSubscription = session.exitCode.listen((code) {
        if (mounted) {
          terminal.write('\r\nthe process exited with exit code $code\r\n');
        }
      });
      terminal.onOutput = (data) {
        _activateCommandInput.add(
          data,
          (input) =>
              unawaited(_writeCobraInput(service, session.streamId, input)),
        );
      };
      terminal.onResize = (columns, rows, _, _) {
        unawaited(_resizeCobraPty(service, session.streamId, columns, rows));
      };
    } catch (error) {
      if (mounted) {
        terminal.write('\r\nUnable to start Cobra API terminal: $error\r\n');
      }
    }
  }

  Future<void> _writeCobraInput(
    CobraService service,
    int streamId,
    String data,
  ) async {
    try {
      await service.writePty(streamId, utf8.encode(data));
    } catch (error) {
      if (mounted) terminal.write('\r\nTerminal input failed: $error\r\n');
    }
  }

  Future<void> _resizeCobraPty(
    CobraService service,
    int streamId,
    int columns,
    int rows,
  ) async {
    try {
      await service.resizePty(streamId, columns: columns, rows: rows);
    } catch (error) {
      if (mounted) terminal.write('\r\nTerminal resize failed: $error\r\n');
    }
  }

  void _startLocalPty() {
    ipcHelper
        .start(
          shell,
          Platform.environment,
          columns: terminal.viewWidth > 0 ? terminal.viewWidth : 80,
          rows: terminal.viewHeight > 0 ? terminal.viewHeight : 25,
        )
        .then((pty) {
          if (!mounted) {
            pty.kill();
            return;
          }

          pty.output
              .cast<List<int>>()
              .transform(const Utf8Decoder())
              .listen(terminal.write);

          pty.exitCode.then((code) {
            if (mounted) {
              terminal.write('\r\nthe process exited with exit code $code\r\n');
            }
          });

          terminal.onOutput = (data) {
            _activateCommandInput.add(
              data,
              (input) => pty.write(const Utf8Encoder().convert(input)),
            );
          };

          terminal.onResize = (w, h, pw, ph) {
            pty.resize(h, w);
          };
        })
        .catchError((Object error) {
          if (mounted) {
            terminal.write(
              '\r\nUnable to start terminal: ${error.toString()}\r\n',
            );
          }
        });
  }

  @override
  void dispose() {
    _aiTerminalHideTimer?.cancel();
    _cobraOutputSubscription?.cancel();
    _cobraExitSubscription?.cancel();
    _cobraErrorSubscription?.cancel();
    final service = _cobraService;
    final session = _cobraSession;
    if (service != null && session != null) {
      unawaited(service.closePty(session.streamId));
    }
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final terminalView = TerminalView(
      terminal,
      controller: terminalController,
      autofocus: true,
      backgroundOpacity: 0.7,
      textStyle: const TerminalStyle(fontFamily: 'monospace', fontSize: 14),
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
    );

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
                  return ValueListenableBuilder<TtsVisualState>(
                    valueListenable: ttsIpcService.visualState,
                    builder: (context, state, _) {
                      return CustomPaint(
                        painter: ElectronOrbitPainter(
                          progress: _controller.value,
                          audioAmplitude: state.amplitude,
                        ),
                        child: const SizedBox.expand(),
                      );
                    },
                  );
                },
              ),
            ),
            if (_terminalVisible)
              _aiModeActive
                  ? FlipTileGrid.widget(
                      key: const ValueKey('ai-terminal-snap'),
                      duration: _aiSnapDuration,
                      repeat: false,
                      child: SizedBox.expand(child: terminalView),
                    )
                  : terminalView,
            Positioned(
              left: 20,
              right: 20,
              bottom: 32,
              child: ValueListenableBuilder<TtsVisualState>(
                valueListenable: ttsIpcService.visualState,
                builder: (context, state, _) {
                  if (state.text.isEmpty) return const SizedBox.shrink();

                  final start = state.wordStart
                      .clamp(0, state.text.length)
                      .toInt();
                  final end = state.wordEnd
                      .clamp(start, state.text.length)
                      .toInt();
                  final hasCurrentWord = end > start;

                  return IgnorePointer(
                    child: Container(
                      constraints: const BoxConstraints(maxHeight: 128),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xE9080D18),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: const Color(0x9938E8FF),
                          width: 1,
                        ),
                        boxShadow: const [
                          BoxShadow(
                            color: Color(0x5538E8FF),
                            blurRadius: 18,
                            spreadRadius: 1,
                          ),
                        ],
                      ),
                      child: SingleChildScrollView(
                        reverse: true,
                        child: RichText(
                          textAlign: TextAlign.center,
                          text: TextSpan(
                            style: const TextStyle(
                              color: Color(0xFFE7F8FF),
                              fontSize: 17,
                              height: 1.35,
                              fontWeight: FontWeight.w500,
                            ),
                            children: [
                              if (hasCurrentWord)
                                TextSpan(text: state.text.substring(0, start)),
                              if (hasCurrentWord)
                                TextSpan(
                                  text: state.text.substring(start, end),
                                  style: const TextStyle(
                                    color: Color(0xFF75F4FF),
                                    fontWeight: FontWeight.w800,
                                    shadows: [
                                      Shadow(
                                        color: Color(0xCC20DFFF),
                                        blurRadius: 12,
                                      ),
                                    ],
                                  ),
                                ),
                              TextSpan(
                                text: state.text.substring(
                                  hasCurrentWord ? end : 0,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ActivateCommandInput {
  _ActivateCommandInput({required this.terminal, required this.onMode});

  final Terminal terminal;
  final ValueChanged<String> onMode;

  String _candidate = '';
  String _activateLine = '';
  bool _intercepting = false;
  bool _skipLineFeed = false;

  void add(String data, void Function(String) forward) {
    for (final rune in data.runes) {
      final char = String.fromCharCode(rune);

      if (_skipLineFeed) {
        _skipLineFeed = false;
        if (char == '\n') continue;
      }

      if (_intercepting) {
        _handleActivateInput(char);
        continue;
      }

      if (_candidate.isEmpty) {
        if (char == 'a') {
          _candidate = char;
          terminal.write(char);
        } else {
          forward(char);
        }
        continue;
      }

      _candidate += char;
      if (char == '\r' || char == '\n') {
        final command = _candidate.substring(0, _candidate.length - 1);
        if (command == 'activate') {
          terminal.write('\r\n');
          _runActivateCommand(command);
          _skipLineFeed = char == '\r';
        } else {
          _eraseCandidateEcho(_candidate.length - 1);
          forward(_candidate);
        }
        _candidate = '';
        continue;
      }

      if (_candidate == 'activate') {
        terminal.write(char);
        continue;
      }
      if (_candidate.startsWith('activate') &&
          _candidate.length == 'activate'.length + 1 &&
          _candidate.substring('activate'.length).trim().isEmpty) {
        _intercepting = true;
        _activateLine = _candidate;
        terminal.write(char);
        _candidate = '';
        continue;
      }

      if ('activate'.startsWith(_candidate)) {
        terminal.write(char);
      } else {
        _eraseCandidateEcho(_candidate.length - 1);
        forward(_candidate);
        _candidate = '';
      }
    }
  }

  void _eraseCandidateEcho(int characterCount) {
    if (characterCount <= 0) return;
    terminal.write(List.filled(characterCount, '\b \b').join());
  }

  void _handleActivateInput(String char) {
    if (char == '\r' || char == '\n') {
      terminal.write('\r\n');
      _runActivateCommand(_activateLine);
      _reset();
      _skipLineFeed = char == '\r';
    } else if (char == '\b' || char == '\x7f') {
      if (_activateLine.isNotEmpty) {
        final runes = _activateLine.runes.toList()..removeLast();
        _activateLine = String.fromCharCodes(runes);
        terminal.write('\b \b');
      }
    } else if (char == '\x03') {
      terminal.write('^C\r\n');
      _reset();
    } else if (char == '\x15') {
      _activateLine = '';
      terminal.write('\r\x1b[2K');
    } else {
      _activateLine += char;
      terminal.write(char);
    }
  }

  void _runActivateCommand(String commandLine) {
    final arguments = commandLine.trim().split(RegExp(r'\s+'));
    if (arguments.length == 2 &&
        (arguments[1] == '-h' || arguments[1] == '--help')) {
      terminal.write(
        'Usage: activate --mode <mode> | activate -m <mode>\r\n'
        'Options:\r\n'
        '  -m, --mode <mode>  Select an application mode\r\n'
        '  -h, --help         Show this help\r\n',
      );
      return;
    }

    if (arguments.length == 3 &&
        (arguments[1] == '-m' || arguments[1] == '--mode') &&
        arguments[2].isNotEmpty) {
      onMode(arguments[2]);
      return;
    }

    terminal.write('activate is reserved keyword\r\n');
  }

  void _reset() {
    _activateLine = '';
    _intercepting = false;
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
