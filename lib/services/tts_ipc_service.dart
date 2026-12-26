import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:aran/ipc/IPC_helper.dart';
import 'package:aran/ipc/ghost_ipc.dart';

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

class TtsIpcService {
  TtsIpcService();

  static const int _maxQueuedRequests = 32;
  static const int _maxTextLength = 8192;
  static const int _maxRememberedRequests = 256;
  static const MethodChannel _ttsMethods = MethodChannel('orbitx/tts');
  static const EventChannel _ttsEvents = EventChannel('orbitx/tts_events');

  final ValueNotifier<TtsVisualState> visualState = ValueNotifier(
    const TtsVisualState(),
  );
  final Map<String, String> _utteranceText = {};
  final Set<String> _handledRequestIds = <String>{};
  Future<void> _ipcEventTail = Future<void>.value();
  StreamSubscription<GipPacket>? _cobraTtsSubscription;
  StreamSubscription<dynamic>? _nativeSubscription;
  String? _activeUtteranceId;
  int _nextUtteranceId = 0;
  int _queuedRequests = 0;
  bool _started = false;
  bool _disposed = false;

  Future<void> speak(String text) async {
    if (!Platform.isAndroid) {
      throw UnsupportedError('Native TTS is only available on Android.');
    }
    if (_disposed) {
      throw StateError('The TTS service has been disposed.');
    }

    final normalizedText = text.trim();
    if (normalizedText.isEmpty) {
      throw const FormatException('TTS request text is empty or invalid.');
    }
    if (normalizedText.length > _maxTextLength) {
      throw FormatException(
        'TTS request text exceeds $_maxTextLength characters.',
      );
    }

    await start();
    final utteranceId =
        'flutter-${DateTime.now().microsecondsSinceEpoch}-${++_nextUtteranceId}';
    await _speakLocally(normalizedText, utteranceId);
  }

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
    try {
      _cobraTtsSubscription = cobraApiService.onTtsRequest.listen(
        _enqueueTtsRequest,
      );
      unawaited(_maintainCobraConnection());
    } catch (error, stack) {
      _reportError(error, stack);
    }
  }

  Future<void> _maintainCobraConnection() async {
    var retrySeconds = 1;
    while (!_disposed) {
      if (!cobraApiService.isConnected) {
        try {
          await connectCobraApi();
          retrySeconds = 1;
        } catch (error, stack) {
          _reportError(error, stack);
          await Future<void>.delayed(Duration(seconds: retrySeconds));
          retrySeconds = (retrySeconds * 2).clamp(1, 30).toInt();
          continue;
        }
      }

      try {
        await cobraApiService.onDisconnected.first.timeout(
          const Duration(seconds: 30),
        );
        retrySeconds = 1;
      } on TimeoutException {
        // Check the connection periodically in case the socket state changed
        // without delivering a stream event.
      } catch (error, stack) {
        if (!_disposed) _reportError(error, stack);
      }
    }
  }

  void _enqueueTtsRequest(GipPacket packet) {
    if (_disposed) return;
    if (_queuedRequests >= _maxQueuedRequests) {
      unawaited(
        _replyToTtsRequest(
          packet,
          accepted: false,
          error: 'TTS request queue is full.',
        ).catchError((Object error, StackTrace stack) {
          _reportError(error, stack);
        }),
      );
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
    String? utteranceId;
    try {
      final requestKey = packet.requestId == 0
          ? null
          : '${packet.streamId}-${packet.requestId}';
      if (requestKey != null && _handledRequestIds.contains(requestKey)) {
        await _replyToTtsRequest(packet, accepted: true);
        return;
      }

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

      utteranceId = requestKey ?? '${packet.streamId}-${++_nextUtteranceId}';
      final text = rawText.trim();
      await _speakLocally(text, utteranceId);
      await _replyToTtsRequest(packet, accepted: true);
      if (requestKey != null) {
        _handledRequestIds.add(requestKey);
        if (_handledRequestIds.length > _maxRememberedRequests) {
          _handledRequestIds.remove(_handledRequestIds.first);
        }
      }
    } catch (error) {
      if (utteranceId != null) {
        _utteranceText.remove(utteranceId);
      }
      await _replyToTtsRequest(
        packet,
        accepted: false,
        error: error.toString(),
      );
      rethrow;
    }
  }

  Future<void> _speakLocally(String text, String utteranceId) async {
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

  Future<void> _replyToTtsRequest(
    GipPacket packet, {
    required bool accepted,
    String? error,
  }) {
    if (packet.requestId == 0) return Future<void>.value();
    return cobraApiService.send(
      GipPacket.json(
        type: accepted ? GipMessage.response : GipMessage.error,
        flags: GipFlags.response | (accepted ? 0 : GipFlags.error),
        streamId: packet.streamId,
        requestId: packet.requestId,
        value: accepted
            ? {'accepted': true}
            : {'code': 'TTS_FAILED', 'message': error ?? 'TTS request failed.'},
      ),
    );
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
      case 'duplicate':
        _utteranceText.remove(utteranceId);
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

    await _cobraTtsSubscription?.cancel();
    _cobraTtsSubscription = null;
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
    await cobraApiService.dispose();
    visualState.dispose();
  }
}

final TtsIpcService ttsIpcService = TtsIpcService();
