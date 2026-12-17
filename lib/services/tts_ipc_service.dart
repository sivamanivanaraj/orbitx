import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:orbitx/ipc/IPC_helper.dart';
import 'package:orbitx/ipc/ghost_ipc.dart';

@immutable
class TtsVisualState {
  const TtsVisualState({
    this.text = '',
    this.wordStart = -1,
    this.wordEnd = -1,
    this.amplitude = 0,
    this.speaking = false,
  });

  final String text;
  final int wordStart;
  final int wordEnd;
  final double amplitude;
  final bool speaking;
}

class _TcpTtsClient {
  _TcpTtsClient(this.service);

  final CobraService service;
  final List<StreamSubscription<dynamic>> subscriptions = [];
}

class TtsIpcService {
  TtsIpcService();

  static const int tcpPort = 8765;
  static const int _maxTcpClients = 16;
  static const int _maxQueuedRequests = 32;
  static const int _maxTextLength = 8192;
  static const int _maxTcpPayload = 64 * 1024;
  static const MethodChannel _ttsMethods = MethodChannel('orbitx/tts');
  static const EventChannel _ttsEvents = EventChannel('orbitx/tts_events');

  final ValueNotifier<TtsVisualState> visualState = ValueNotifier(
    const TtsVisualState(),
  );
  final Set<_TcpTtsClient> _tcpClients = {};
  final Map<String, String> _utteranceText = {};
  Future<void> _ipcEventTail = Future<void>.value();
  StreamSubscription<GipPacket>? _unixTtsSubscription;
  StreamSubscription<dynamic>? _nativeSubscription;
  StreamSubscription<Socket>? _tcpAcceptSubscription;
  ServerSocket? _tcpServer;
  String? _unixSocketPath;
  String? _activeUtteranceId;
  int _nextUtteranceId = 0;
  int _queuedRequests = 0;
  bool _started = false;
  bool _disposed = false;

  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    if (!Platform.isAndroid) {
      developer.log(
        'Android TTS output is unavailable on this platform.',
        name: 'orbitx.tts_ipc',
      );
      return;
    }

    _nativeSubscription = _ttsEvents.receiveBroadcastStream().listen(
      _onNativeEvent,
      onError: (Object error, StackTrace stack) => _reportError(error, stack),
    );
    _unixTtsSubscription = cobraIpcHost.onTtsRequest.listen(_enqueueTtsRequest);

    try {
      _unixSocketPath = await startIpc();
    } catch (error, stack) {
      _reportError(error, stack);
    }

    try {
      final server = await ServerSocket.bind(InternetAddress.anyIPv4, tcpPort);
      if (_disposed) {
        await server.close();
        return;
      }
      _tcpServer = server;
      _tcpAcceptSubscription = server.listen(
        _acceptTcpClient,
        onError: (Object error, StackTrace stack) => _reportError(error, stack),
      );
      developer.log(
        'TTS GIP endpoints ready: Unix ${_unixSocketPath ?? "unavailable"}, '
        'TCP 0.0.0.0:$tcpPort',
        name: 'orbitx.tts_ipc',
      );
    } catch (error, stack) {
      _reportError(error, stack);
    }
  }

  void _acceptTcpClient(Socket socket) {
    if (_disposed) {
      socket.destroy();
      return;
    }
    if (_tcpClients.length >= _maxTcpClients) {
      socket.destroy();
      _reportError(
        StateError('TTS TCP client limit reached.'),
        StackTrace.current,
      );
      return;
    }

    final service = CobraService(maxPayload: _maxTcpPayload);
    final client = _TcpTtsClient(service);
    client.subscriptions
      ..add(service.onTtsRequest.listen(_enqueueTtsRequest))
      ..add(
        service.errors.listen(
          (error) => _reportError(error, StackTrace.current),
        ),
      );

    _tcpClients.add(client);
    try {
      service.attachSocket(socket);
    } catch (error, stack) {
      _reportError(error, stack);
      socket.destroy();
      unawaited(_disposeTcpClient(client));
      return;
    }

    unawaited(
      socket.done.then<void>((_) => _disposeTcpClient(client)).catchError((
        Object error,
        StackTrace stack,
      ) {
        _reportError(error, stack);
        return _disposeTcpClient(client);
      }),
    );
  }

  Future<void> _disposeTcpClient(_TcpTtsClient client) async {
    if (!_tcpClients.remove(client)) return;
    for (final subscription in client.subscriptions) {
      await subscription.cancel();
    }
    await client.service.dispose();
  }

  void _enqueueTtsRequest(GipPacket packet) {
    if (_disposed) return;
    if (_queuedRequests >= _maxQueuedRequests) {
      _reportError(
        StateError('TTS request queue is full.'),
        StackTrace.current,
      );
      return;
    }

    _queuedRequests++;
    _ipcEventTail = _ipcEventTail
        .then((_) => _handleTtsRequest(packet))
        .catchError((Object error, StackTrace stack) {
          _reportError(error, stack);
        })
        .whenComplete(() => _queuedRequests--);
  }

  Future<void> _handleTtsRequest(GipPacket packet) async {
    if (_disposed) return;
    final request = packet.json();
    final rawText = request['text'];
    if (rawText is! String || rawText.trim().isEmpty) {
      throw const FormatException('TTS request text is empty or invalid.');
    }
    if (rawText.length > _maxTextLength) {
      throw FormatException(
        'TTS request text exceeds $_maxTextLength characters.',
      );
    }

    final utteranceId = '${packet.streamId}-${++_nextUtteranceId}';
    final text = rawText.trim();
    _utteranceText[utteranceId] = text;
    try {
      await _ttsMethods.invokeMethod<void>('speak', {
        'text': text,
        'utteranceId': utteranceId,
      });
    } catch (_) {
      _utteranceText.remove(utteranceId);
      rethrow;
    }
  }

  void _onNativeEvent(dynamic event) {
    if (_disposed) return;
    if (event is! Map) {
      _reportError(
        const FormatException('Invalid native TTS event.'),
        StackTrace.current,
      );
      return;
    }

    final type = event['type'];
    final utteranceId = event['utteranceId'];
    if (type is! String || utteranceId is! String) {
      _reportError(
        const FormatException('Native TTS event is missing its type or ID.'),
        StackTrace.current,
      );
      return;
    }

    switch (type) {
      case 'start':
        if (!_utteranceText.containsKey(utteranceId)) return;
        _activeUtteranceId = utteranceId;
        visualState.value = TtsVisualState(speaking: true);
        break;
      case 'word':
        if (_activeUtteranceId != utteranceId) return;
        final start = event['start'];
        final end = event['end'];
        final text = _utteranceText[utteranceId];
        if (text == null || start is! int || end is! int) return;
        final wordStart = start.clamp(0, text.length).toInt();
        final wordEnd = end.clamp(wordStart, text.length).toInt();
        visualState.value = TtsVisualState(
          text: text.substring(0, wordEnd),
          wordStart: wordStart,
          wordEnd: wordEnd,
          amplitude: visualState.value.amplitude,
          speaking: true,
        );
        break;
      case 'amplitude':
        if (_activeUtteranceId != utteranceId) return;
        final amplitude = event['value'];
        if (amplitude is! num) return;
        visualState.value = TtsVisualState(
          text: visualState.value.text,
          wordStart: visualState.value.wordStart,
          wordEnd: visualState.value.wordEnd,
          amplitude: amplitude.toDouble().clamp(0.0, 1.0),
          speaking: visualState.value.speaking,
        );
        break;
      case 'done':
        final text = _utteranceText.remove(utteranceId);
        if (_activeUtteranceId == utteranceId) {
          _activeUtteranceId = null;
          visualState.value = TtsVisualState(
            text: text ?? visualState.value.text,
          );
        }
        break;
      case 'error':
        final message = event['message'] as String? ?? 'Android TTS failed.';
        _utteranceText.remove(utteranceId);
        if (_activeUtteranceId == utteranceId) {
          _activeUtteranceId = null;
          visualState.value = TtsVisualState(text: visualState.value.text);
        }
        _reportError(StateError(message), StackTrace.current);
        break;
      case 'stopped':
        _utteranceText.remove(utteranceId);
        if (_activeUtteranceId == utteranceId) {
          _activeUtteranceId = null;
          visualState.value = TtsVisualState(text: visualState.value.text);
        }
        break;
    }
  }

  void _reportError(Object error, StackTrace stack) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stack,
        library: 'OrbitX TTS IPC',
      ),
    );
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;

    await _unixTtsSubscription?.cancel();
    _unixTtsSubscription = null;
    await _tcpAcceptSubscription?.cancel();
    _tcpAcceptSubscription = null;
    await _tcpServer?.close();
    _tcpServer = null;
    for (final client in _tcpClients.toList()) {
      await _disposeTcpClient(client);
    }
    await _nativeSubscription?.cancel();
    _nativeSubscription = null;
    await _ipcEventTail;
    if (Platform.isAndroid) {
      try {
        await _ttsMethods.invokeMethod<void>('stop');
      } catch (error, stack) {
        _reportError(error, stack);
      }
    }
    await disposeCobraIpc();
    visualState.dispose();
  }
}

final TtsIpcService ttsIpcService = TtsIpcService();
