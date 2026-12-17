import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:audio_stream_player/audio_stream_player.dart';
import 'package:flutter/foundation.dart';
import 'package:orbitx/ipc/IPC_helper.dart';
import 'package:orbitx/ipc/ghost_ipc.dart';

class TtsIpcService {
  TtsIpcService();

  final CobraService _cobra = cobra;
  final Map<int, AudioStreamPlayer> _players = {};
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  Future<void> _audioEventTail = Future<void>.value();
  Timer? _retryTimer;
  Future<void>? _connectTask;
  bool _started = false;
  bool _disposed = false;

  String get _socketPath {
    final ghostSocketPath = Platform.environment['GHOST_TTS_SOCK'];
    if (ghostSocketPath != null && ghostSocketPath.isNotEmpty) {
      return ghostSocketPath;
    }

    final configuredPath = Platform.environment['COBRA_SOCK'];
    if (configuredPath != null && configuredPath.isNotEmpty) {
      return configuredPath;
    }

    if (Platform.isAndroid) {
      return '/data/data/com.shiva2232.orbitx/files/home/cobra.sock';
    }

    final home = Platform.environment['HOME'] ?? Directory.current.path;
    return '$home/cobra.sock';
  }

  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    if (Platform.isWindows) {
      developer.log(
        'Unix-domain TTS IPC is not supported on Windows.',
        name: 'orbitx.tts_ipc',
      );
      return;
    }
    await _connect();
  }

  Future<void> _connect() {
    if (_disposed || _cobra.isConnected || _connectTask != null) {
      return _connectTask ?? Future<void>.value();
    }
    final task = _connectToSocket();
    _connectTask = task;
    return task;
  }

  Future<void> _connectToSocket() async {
    try {
      await _cobra.connectUnix(_socketPath);
      _subscribe();
      await _cobra.hello();
      if (_disposed) {
        await _cobra.disconnect();
        return;
      }
      developer.log(
        'Connected to TTS IPC at $_socketPath',
        name: 'orbitx.tts_ipc',
      );
    } on SocketException catch (error) {
      for (final subscription in _subscriptions) {
        await subscription.cancel();
      }
      _subscriptions.clear();
      await _cobra.disconnect();
      if (!_disposed) {
        developer.log(
          'TTS IPC unavailable at $_socketPath; retrying.',
          name: 'orbitx.tts_ipc',
          error: error,
        );
        _retryTimer = Timer(const Duration(seconds: 2), () {
          _retryTimer = null;
          unawaited(_connect());
        });
      }
    } catch (error) {
      for (final subscription in _subscriptions) {
        await subscription.cancel();
      }
      _subscriptions.clear();
      await _cobra.disconnect();
      rethrow;
    } finally {
      _connectTask = null;
    }
  }

  void _subscribe() {
    _subscriptions
      ..add(_cobra.onAudioStart.listen(_enqueueAudioEvent))
      ..add(_cobra.onAudioPcm.listen(_enqueueAudioEvent))
      ..add(_cobra.onAudioEnd.listen(_enqueueAudioEvent))
      ..add(
        _cobra.errors.listen((error) {
          _reportError(error, StackTrace.current);
        }),
      );
  }

  void _enqueueAudioEvent(GipPacket packet) {
    _audioEventTail = _audioEventTail
        .then((_) => _handleAudioEvent(packet))
        .catchError((Object error, StackTrace stack) {
          _reportError(error, stack);
        });
  }

  Future<void> _handleAudioEvent(GipPacket packet) async {
    switch (packet.type) {
      case GipMessage.audioStart:
        final format = packet.json();
        final codec = format['codec'];
        final sampleRate = format['sample_rate'];
        final channels = format['channels'];
        final bitsPerSample = format['bits_per_sample'];
        if (codec != 'pcm_s16le' ||
            sampleRate is! int ||
            channels is! int ||
            bitsPerSample != 16) {
          throw FormatException('Unsupported TTS audio format: $format');
        }

        final previous = _players.remove(packet.streamId);
        if (previous != null) {
          await _disposePlayer(previous);
        }
        final player = await AudioStreamPlayer.create(
          sampleRate: sampleRate,
          channels: channels,
          format: PcmFormat.s16le,
        );
        if (_disposed) {
          await player.dispose();
          return;
        }
        _players[packet.streamId] = player;
        await player.play();
        break;
      case GipMessage.audioPcm:
        final player = _players[packet.streamId];
        if (player == null) {
          throw StateError(
            'Received TTS PCM before audio start for stream '
            '${packet.streamId}.',
          );
        }
        await player.feed(packet.data);
        break;
      case GipMessage.audioEnd:
        final result = packet.json();
        if (result['ok'] == false) {
          _reportError(
            StateError(
              'TTS synthesis failed: ${result['error'] ?? 'unknown error'}',
            ),
            StackTrace.current,
          );
        }
        final player = _players[packet.streamId];
        if (player == null) {
          throw StateError(
            'Received TTS audio end without audio start for stream '
            '${packet.streamId}.',
          );
        }
        unawaited(_finishPlayback(packet.streamId, player));
        break;
    }
  }

  Future<void> _finishPlayback(int streamId, AudioStreamPlayer player) async {
    try {
      await player.endOfStream();
    } catch (error, stack) {
      _reportError(error, stack);
    } finally {
      if (identical(_players[streamId], player)) {
        _players.remove(streamId);
      }
      await _disposePlayer(player);
    }
  }

  Future<void> _disposePlayer(AudioStreamPlayer player) async {
    try {
      await player.stop();
    } catch (error, stack) {
      _reportError(error, stack);
    }
    try {
      await player.dispose();
    } catch (error, stack) {
      _reportError(error, stack);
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
    _retryTimer?.cancel();
    _retryTimer = null;
    await _connectTask;
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    await _audioEventTail;

    final players = _players.values.toList();
    _players.clear();
    for (final player in players) {
      await _disposePlayer(player);
    }
    await disposeCobraIpc();
  }
}
