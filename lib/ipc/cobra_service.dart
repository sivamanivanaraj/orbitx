import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'gip_packet.dart';
import 'receiver.dart';

class CobraException implements Exception {
  CobraException(this.message);
  final String message;
  @override
  String toString() => 'CobraException: $message';
}

class PtySession {
  const PtySession({
    required this.streamId,
    this.processId,
  });

  final int streamId;
  final int? processId;
}

class CobraService {
  CobraService({
    this.maxPayload = gipDefaultMaxPayload,
  });

  final int maxPayload;

  Socket? _socket;
  StreamSubscription<List<int>>? _subscription;
  GipStreamDecoder _decoder = GipStreamDecoder();
  final StreamController<GipPacket> _allPackets =
      StreamController<GipPacket>.broadcast();
  final StreamController<GipPacket> _androidEvents =
      StreamController<GipPacket>.broadcast();
  final StreamController<GipPacket> _ptyOutput =
      StreamController<GipPacket>.broadcast();
  final StreamController<GipPacket> _audioStart =
      StreamController<GipPacket>.broadcast();
  final StreamController<GipPacket> _audioPcm =
      StreamController<GipPacket>.broadcast();
  final StreamController<GipPacket> _audioRms =
      StreamController<GipPacket>.broadcast();
  final StreamController<GipPacket> _audioEnd =
      StreamController<GipPacket>.broadcast();
  final StreamController<Object> _errors =
      StreamController<Object>.broadcast();

  final Map<int, Completer<GipPacket>> _pending = {};
  final Map<String, CobraPacketHandler> _customReceivers = {};
  final Map<int, int> _outgoingSequences = {};

  Future<void> _writeTail = Future<void>.value();
  int _nextRequestId = 1;
  int _nextStreamId = 1;
  bool _disposed = false;

  bool get isConnected => _socket != null;

  Stream<GipPacket> get packets => _allPackets.stream;
  Stream<GipPacket> get onAndroidEvent => _androidEvents.stream;
  Stream<GipPacket> get onPtyOutput => _ptyOutput.stream;
  Stream<GipPacket> get onAudioStart => _audioStart.stream;
  Stream<GipPacket> get onAudioPcm => _audioPcm.stream;
  Stream<GipPacket> get onAudioRms => _audioRms.stream;
  Stream<GipPacket> get onAudioEnd => _audioEnd.stream;
  Stream<Object> get errors => _errors.stream;

  /// Connect to the GIP v1 Unix-domain stream socket.
  ///
  /// On Android, verify that this process can access the socket path. A
  /// separately installed Termux process normally has a different UID.
  Future<void> connectUnix(String socketPath) async {
    if (_disposed) throw CobraException('service is disposed');
    if (_socket != null) throw CobraException('already connected');

    final address = InternetAddress(
      socketPath,
      type: InternetAddressType.unix,
    );
    final socket = await Socket.connect(address, 0);
    _decoder = GipStreamDecoder(maxPayload: maxPayload);
    _socket = socket;

    _subscription = socket.listen(
      _onBytes,
      onError: (Object error, StackTrace stack) {
        _errors.add(error);
        _failPending(error);
        _socket = null;
      },
      onDone: () {
        _socket = null;
        _failPending(CobraException('socket disconnected'));
      },
      cancelOnError: true,
    );
  }

  /// Optional handshake. The server/broker must answer with MsgWelcome.
  Future<GipPacket> hello({
    String client = 'ghost-flutter',
    String clientVersion = '1.0.0',
    List<String> capabilities = const [
      'android',
      'tty',
      'tts',
      'audio',
      'custom',
    ],
    Duration timeout = const Duration(seconds: 5),
  }) {
    return request(
      type: GipMessage.hello,
      json: {
        'client': client,
        'client_version': clientVersion,
        'capabilities': capabilities,
      },
      expectedType: GipMessage.welcome,
      timeout: timeout,
    );
  }

  /// Sends a packet. Calls are serialized so packet bytes cannot interleave.
  Future<void> send(GipPacket packet) {
    final socket = _socket;
    if (socket == null) {
      return Future.error(CobraException('not connected'));
    }

    final sequence = packet.sequence == 0
        ? (_outgoingSequences[packet.streamId] ?? 0) + 1
        : packet.sequence;
    _outgoingSequences[packet.streamId] = sequence;

    final framed = GipPacket(
      type: packet.type,
      flags: packet.flags,
      streamId: packet.streamId,
      sequence: sequence,
      requestId: packet.requestId,
      data: packet.data,
    ).encode(maxPayload: maxPayload);

    final completer = Completer<void>();
    _writeTail = _writeTail.then((_) {
      final current = _socket;
      if (current == null) {
        throw CobraException('socket disconnected before write');
      }
      current.add(framed);
      return current.flush();
    }).then((_) {
      if (!completer.isCompleted) completer.complete();
    }).catchError((Object error, StackTrace stack) {
      if (!completer.isCompleted) completer.completeError(error, stack);
      _errors.add(error);
    });

    return completer.future;
  }

  Future<GipPacket> request({
    required int type,
    Map<String, dynamic>? json,
    Uint8List? data,
    int streamId = 0,
    int expectedType = GipMessage.response,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (json != null && data != null) {
      throw ArgumentError('provide either json or data, not both');
    }
    final id = _nextRequestId++;
    final completer = Completer<GipPacket>();
    _pending[id] = completer;

    final packet = GipPacket(
      type: type,
      streamId: streamId,
      requestId: id,
      data: data ?? Uint8List.fromList(
        utf8.encode(json == null ? '{}' : jsonEncode(json)),
      ),
    );

    try {
      await send(packet);
      final response = await completer.future.timeout(timeout);
      if (response.type == GipMessage.error ||
          (response.flags & GipFlags.error) != 0) {
        throw CobraException(utf8.decode(response.data, allowMalformed: true));
      }
      if (response.type != expectedType) {
        throw CobraException(
          'unexpected response type ${response.type}; expected $expectedType',
        );
      }
      return response;
    } finally {
      _pending.remove(id);
    }
  }

  /// Send a command to the Kotlin Android peer through the Go broker.
  /// This is socket IPC, not a Flutter Platform Channel. Kotlin must implement
  /// the matching command handler and reply with MsgResponse.
  Future<Map<String, dynamic>> invokeAndroid({
    required String operation,
    Map<String, dynamic> arguments = const {},
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final response = await request(
      type: GipMessage.command,
      json: {
        'target': 'android',
        'operation': operation,
        'arguments': arguments,
      },
      expectedType: GipMessage.response,
      timeout: timeout,
    );
    return response.json();
  }

  Future<PtySession> openPty({
    String shell = '/system/bin/sh',
    int columns = 100,
    int rows = 30,
    String? workingDirectory,
    Map<String, String> environment = const {},
  }) async {
    final streamId = _allocateStreamId();
    final response = await request(
      type: GipMessage.ttyOpen,
      streamId: streamId,
      json: {
        'shell': shell,
        'columns': columns,
        'rows': rows,
        if (workingDirectory != null) 'working_directory': workingDirectory,
        'environment': environment,
      },
      expectedType: GipMessage.response,
    );
    final body = response.json();
    return PtySession(
      streamId: streamId,
      processId: body['process_id'] as int?,
    );
  }

  Future<void> writePty(int streamId, List<int> bytes) {
    return send(GipPacket(
      type: GipMessage.ttyInput,
      streamId: streamId,
      data: Uint8List.fromList(bytes),
    ));
  }

  Future<void> resizePty(
    int streamId, {
    required int columns,
    required int rows,
  }) {
    return send(GipPacket.json(
      type: GipMessage.ttyResize,
      streamId: streamId,
      value: {'columns': columns, 'rows': rows},
    ));
  }

  Future<void> closePty(int streamId) {
    return send(GipPacket(
      type: GipMessage.ttyClose,
      streamId: streamId,
    ));
  }

  Future<void> sendTtsRequest({
    required String text,
    String? voice,
    int streamId = 0,
  }) {
    return send(GipPacket.json(
      type: GipMessage.ttsRequest,
      streamId: streamId == 0 ? _allocateStreamId() : streamId,
      value: {
        'text': text,
        if (voice != null) 'voice': voice,
      },
    ));
  }

  Future<void> stopTts(int streamId) {
    return send(GipPacket(
      type: GipMessage.audioStop,
      streamId: streamId,
    ));
  }

  void registerCustomReceiver(String name, CobraPacketHandler handler) {
    if (name.isEmpty) throw ArgumentError.value(name, 'name');
    _customReceivers[name] = handler;
  }

  void unregisterCustomReceiver(String name) {
    _customReceivers.remove(name);
  }

  Future<void> sendCustom({
    required String receiver,
    required String action,
    Map<String, dynamic> payload = const {},
    int streamId = 0,
  }) {
    return send(GipPacket.json(
      type: GipMessage.extension,
      streamId: streamId,
      value: {
        'receiver': receiver,
        'action': action,
        'payload': payload,
      },
    ));
  }

  void _onBytes(List<int> bytes) {
    try {
      for (final packet in _decoder.add(bytes)) {
        _dispatch(packet);
      }
    } catch (error) {
      _errors.add(error);
      _socket?.destroy();
      _socket = null;
      _failPending(error);
    }
  }

  void _dispatch(GipPacket packet) {
    _allPackets.add(packet);

    if (packet.requestId != 0) {
      final pending = _pending[packet.requestId];
      if (pending != null && !pending.isCompleted) {
        pending.complete(packet);
        return;
      }
    }

    switch (packet.type) {
      case GipMessage.systemEvent:
        _androidEvents.add(packet);
        break;
      case GipMessage.processEvent:
        // Process lifecycle events remain available on the general packets
        // stream; applications can filter them without conflating them with
        // Android system events.
        break;
      case GipMessage.ttyOutput:
        _ptyOutput.add(packet);
        break;
      case GipMessage.audioStart:
        _audioStart.add(packet);
        break;
      case GipMessage.audioPcm:
        _audioPcm.add(packet);
        break;
      case GipMessage.audioRms:
        _audioRms.add(packet);
        break;
      case GipMessage.audioEnd:
        _audioEnd.add(packet);
        break;
      case GipMessage.extension:
        _dispatchCustom(packet);
        break;
    }
  }

  void _dispatchCustom(GipPacket packet) {
    try {
      final envelope = packet.json();
      final receiver = envelope['receiver'] as String?;
      if (receiver == null) return;
      final handler = _customReceivers[receiver];
      if (handler != null) {
        Future.sync(() => handler(packet)).catchError(_errors.add);
      }
    } catch (error) {
      _errors.add(error);
    }
  }

  int _allocateStreamId() {
    final id = _nextStreamId++;
    if (_nextStreamId > 0xffffffff) _nextStreamId = 1;
    return id;
  }

  void _failPending(Object error) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
  }

  Future<void> disconnect() async {
    await _subscription?.cancel();
    _subscription = null;
    _socket?.destroy();
    _socket = null;
    _failPending(CobraException('disconnected'));
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await disconnect();
    await _allPackets.close();
    await _androidEvents.close();
    await _ptyOutput.close();
    await _audioStart.close();
    await _audioPcm.close();
    await _audioRms.close();
    await _audioEnd.close();
    await _errors.close();
  }
}
