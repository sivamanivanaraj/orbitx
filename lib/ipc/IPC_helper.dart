import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_pty/flutter_pty.dart';
import 'package:flutter/services.dart';
import 'package:aran/ipc/ghost_ipc.dart';

// GIP packet and receiver definitions are included in this file.

class CobraException implements Exception {
  CobraException(this.message);
  final String message;
  @override
  String toString() => 'CobraException: $message';
}

typedef CobraCommandHandler =
    FutureOr<Map<String, dynamic>> Function(Map<String, dynamic> command);

class PtySession {
  const PtySession({
    required this.streamId,
    required this.output,
    required this.exitCode,
    this.processId,
  });

  final int streamId;
  final int? processId;
  final Stream<Uint8List> output;
  final Stream<int> exitCode;
}

class _PtyEventStreams {
  final output = StreamController<Uint8List>();
  final exitCode = StreamController<int>();

  Future<void> close() async {
    await output.close();
    await exitCode.close();
  }
}

class CobraService {
  CobraService({this.maxPayload = gipDefaultMaxPayload});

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
  final StreamController<GipPacket> _processEvents =
      StreamController<GipPacket>.broadcast();
  final StreamController<GipPacket> _ttsRequests =
      StreamController<GipPacket>.broadcast();
  final StreamController<GipPacket> _callSignals =
      StreamController<GipPacket>.broadcast();
  final StreamController<Object> _errors = StreamController<Object>.broadcast();
  final StreamController<void> _disconnections =
      StreamController<void>.broadcast();

  final Map<int, Completer<GipPacket>> _pending = {};
  final Map<int, _PtyEventStreams> _ptyStreams = {};
  final Map<String, CobraPacketHandler> _customReceivers = {};
  final Map<int, int> _outgoingSequences = {};
  List<Map<String, dynamic>> _iceServers = const [];
  CobraCommandHandler? _commandHandler;

  Future<void> _writeTail = Future<void>.value();
  int _nextRequestId = 1;
  int _nextStreamId = 1;
  bool _disposed = false;

  bool get isConnected => _socket != null;

  Stream<GipPacket> get packets => _allPackets.stream;
  Stream<GipPacket> get onAndroidEvent => _androidEvents.stream;
  Stream<GipPacket> get onPtyOutput => _ptyOutput.stream;
  Stream<GipPacket> get onProcessEvent => _processEvents.stream;
  Stream<GipPacket> get onTtsRequest => _ttsRequests.stream;
  Stream<GipPacket> get onCallSignal => _callSignals.stream;
  List<Map<String, dynamic>> get iceServers => List.unmodifiable(_iceServers);
  Stream<Object> get errors => _errors.stream;
  Stream<void> get onDisconnected => _disconnections.stream;

  void setCommandHandler(CobraCommandHandler handler) {
    _commandHandler = handler;
  }

  /// Connect to the GIP v1 Unix-domain stream socket.
  ///
  /// On Android, verify that this process can access the socket path. A
  /// separately installed Termux process normally has a different UID.
  Future<void> connectUnix(String socketPath) async {
    if (_disposed) throw CobraException('service is disposed');
    if (_socket != null) throw CobraException('already connected');

    final address = InternetAddress(socketPath, type: InternetAddressType.unix);
    final socket = await Socket.connect(address, 0);
    attachSocket(socket);
  }

  /// Connects to the authenticated Cobra API loopback endpoint.
  Future<void> connectTcp({
    required String host,
    required int port,
    required String authToken,
    String client = 'orbitx',
  }) async {
    if (_disposed) throw CobraException('service is disposed');
    if (_socket != null) throw CobraException('already connected');
    if (authToken.isEmpty) throw ArgumentError.value(authToken, 'authToken');

    final socket = await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 5),
    );
    attachSocket(socket);
    try {
      final welcome = await hello(
        client: client,
        clientVersion: '1.0.0',
        authToken: authToken,
        capabilities: const ['android', 'tty', 'tts', 'process', 'call'],
      );
      final rawIceServers = welcome.json()['ice_servers'];
      if (rawIceServers is List) {
        _iceServers = rawIceServers
            .whereType<Map<String, dynamic>>()
            .map((server) => Map<String, dynamic>.from(server))
            .toList(growable: false);
      }
    } catch (_) {
      await disconnect();
      rethrow;
    }
  }

  /// Attach an already accepted socket. Use this when Flutter owns the
  /// ServerSocket and the Go process connects to Flutter.
  void attachSocket(Socket socket) {
    if (_disposed) {
      socket.destroy();
      throw CobraException('service is disposed');
    }
    if (_socket != null) {
      socket.destroy();
      throw CobraException('already connected');
    }

    _decoder = GipStreamDecoder(maxPayload: maxPayload);
    _socket = socket;
    _subscription = socket.listen(
      _onBytes,
      onError: (Object error, StackTrace stack) {
        _errors.add(error);
        _failPending(error);
        _socket = null;
        _disconnections.add(null);
      },
      onDone: () {
        _socket = null;
        _failPending(CobraException('socket disconnected'));
        _disconnections.add(null);
      },
      cancelOnError: true,
    );
  }

  /// Optional handshake. The server/broker must answer with MsgWelcome.
  Future<GipPacket> hello({
    String client = 'ghost-flutter',
    String clientVersion = '1.0.0',
    String? authToken,
    List<String> capabilities = const ['android', 'tty', 'tts', 'custom'],
    Duration timeout = const Duration(seconds: 5),
  }) {
    return request(
      type: GipMessage.hello,
      json: {
        'client': client,
        'client_version': clientVersion,
        'capabilities': capabilities,
        'auth_token': ?authToken,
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
    _writeTail = _writeTail
        .then((_) {
          final current = _socket;
          if (current == null) {
            throw CobraException('socket disconnected before write');
          }
          current.add(framed);
          return current.flush();
        })
        .then((_) {
          if (!completer.isCompleted) completer.complete();
        })
        .catchError((Object error, StackTrace stack) {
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
      data:
          data ??
          Uint8List.fromList(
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

  /// Send a native Android operation through Cobra API to OrbitX's
  /// registered platform-channel handler.
  Future<Map<String, dynamic>> invokeAndroid({
    required String operation,
    Map<String, dynamic> arguments = const {},
    Duration timeout = const Duration(seconds: 10),
  }) {
    return invokeNative(
      target: 'android',
      operation: operation,
      arguments: arguments,
      timeout: timeout,
    );
  }

  Future<Map<String, dynamic>> invokeInstalledApps({
    required String operation,
    Map<String, dynamic> arguments = const {},
    Duration timeout = const Duration(seconds: 10),
  }) {
    return invokeNative(
      target: 'installed_apps',
      operation: operation,
      arguments: arguments,
      timeout: timeout,
    );
  }

  Future<Map<String, dynamic>> invokeNative({
    required String target,
    required String operation,
    Map<String, dynamic> arguments = const {},
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final response = await request(
      type: GipMessage.command,
      json: {'target': target, 'operation': operation, 'arguments': arguments},
      expectedType: GipMessage.response,
      timeout: timeout,
    );
    return response.json();
  }

  Future<Map<String, dynamic>> executeShellCommand(
    String command, {
    String? workingDirectory,
    Duration timeout = const Duration(seconds: 65),
  }) async {
    final response = await request(
      type: GipMessage.command,
      json: {
        'operation': 'execute',
        'command': command,
        'working_directory': ?workingDirectory,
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
    final streams = _PtyEventStreams();
    _ptyStreams[streamId] = streams;
    try {
      final response = await request(
        type: GipMessage.ttyOpen,
        streamId: streamId,
        json: {
          'shell': shell,
          'columns': columns,
          'rows': rows,
          'working_directory': ?workingDirectory,
          'environment': environment,
        },
        expectedType: GipMessage.response,
      );
      final body = response.json();
      return PtySession(
        streamId: streamId,
        processId: body['process_id'] as int?,
        output: streams.output.stream,
        exitCode: streams.exitCode.stream,
      );
    } catch (_) {
      _ptyStreams.remove(streamId);
      await streams.close();
      rethrow;
    }
  }

  Future<void> writePty(int streamId, List<int> bytes) {
    return send(
      GipPacket(
        type: GipMessage.ttyInput,
        streamId: streamId,
        data: Uint8List.fromList(bytes),
      ),
    );
  }

  Future<void> resizePty(
    int streamId, {
    required int columns,
    required int rows,
  }) {
    return send(
      GipPacket.json(
        type: GipMessage.ttyResize,
        streamId: streamId,
        value: {'columns': columns, 'rows': rows},
      ),
    );
  }

  Future<void> closePty(int streamId) {
    return send(
      GipPacket(type: GipMessage.ttyClose, streamId: streamId),
    ).whenComplete(() => _closePtyStreams(streamId));
  }

  Future<void> sendTtsRequest({
    required String text,
    String? voice,
    int streamId = 0,
  }) {
    return send(
      GipPacket.json(
        type: GipMessage.ttsRequest,
        streamId: streamId == 0 ? _allocateStreamId() : streamId,
        value: {'text': text, 'voice': ?voice},
      ),
    );
  }

  Future<void> sendCallSignal({
    required int type,
    required int streamId,
    required Map<String, dynamic> payload,
  }) {
    if (type != GipMessage.call && type != GipMessage.callAnswer) {
      return Future.error(ArgumentError.value(type, 'type'));
    }
    return send(GipPacket.json(type: type, streamId: streamId, value: payload));
  }

  Future<void> acknowledgeCallSignal(GipPacket packet) => send(
    GipPacket.json(
      type: GipMessage.response,
      flags: GipFlags.response,
      streamId: packet.streamId,
      requestId: packet.requestId,
      value: const {'accepted': true},
    ),
  );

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
    return send(
      GipPacket.json(
        type: GipMessage.extension,
        streamId: streamId,
        value: {'receiver': receiver, 'action': action, 'payload': payload},
      ),
    );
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

    if (packet.type == GipMessage.command) {
      unawaited(_replyToCommand(packet));
      return;
    }

    if (packet.requestId != 0) {
      final pending = _pending[packet.requestId];
      if (pending != null && !pending.isCompleted) {
        pending.complete(packet);
        return;
      }
    }

    switch (packet.type) {
      case GipMessage.hello:
        // Flutter is the socket server in this mode. Reply to the Go client's
        // Hello and preserve its request ID for the handshake.
        unawaited(
          send(
            GipPacket.json(
              type: GipMessage.welcome,
              flags: GipFlags.response,
              requestId: packet.requestId,
              value: {
                'protocol_version': gipProtocolVersion,
                'server': 'ghost-flutter',
                'capabilities': ['tty', 'tts', 'custom'],
              },
            ),
          ).catchError((Object error) {
            _errors.add(error);
          }),
        );
        break;
      case GipMessage.systemEvent:
        _androidEvents.add(packet);
        break;
      case GipMessage.processEvent:
        _processEvents.add(packet);
        _dispatchProcessEvent(packet);
        break;
      case GipMessage.ttyOutput:
        _ptyStreams[packet.streamId]?.output.add(packet.data);
        _ptyOutput.add(packet);
        break;
      case GipMessage.ttsRequest:
        _ttsRequests.add(packet);
        break;
      case GipMessage.call:
      case GipMessage.callAnswer:
        _callSignals.add(packet);
        break;
      case GipMessage.extension:
        _dispatchCustom(packet);
        break;
      case GipMessage.error:
        try {
          final error = packet.json();
          _errors.add(
            CobraException(
              '${error['code'] ?? 'COBRA_ERROR'}: '
              '${error['message'] ?? 'Cobra API request failed.'}',
            ),
          );
        } catch (error) {
          _errors.add(error);
        }
        break;
    }
  }

  Future<void> _replyToCommand(GipPacket packet) async {
    try {
      final handler = _commandHandler;
      if (handler == null) {
        throw CobraException('no Android command handler is registered');
      }
      final command = packet.json();
      final response = await handler(command);
      await send(
        GipPacket.json(
          type: GipMessage.response,
          flags: GipFlags.response,
          requestId: packet.requestId,
          streamId: packet.streamId,
          value: response,
        ),
      );
    } catch (error) {
      _errors.add(error);
      try {
        await send(
          GipPacket.json(
            type: GipMessage.error,
            flags: GipFlags.response | GipFlags.error,
            requestId: packet.requestId,
            streamId: packet.streamId,
            value: {
              'code': 'ANDROID_COMMAND_FAILED',
              'message': error.toString(),
            },
          ),
        );
      } catch (sendError) {
        _errors.add(sendError);
      }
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

  void _dispatchProcessEvent(GipPacket packet) {
    try {
      final event = packet.json();
      if (event['event'] != 'exit') return;
      final rawExitCode = event['exit_code'];
      if (rawExitCode is! int) {
        throw const FormatException(
          'Process exit event has no integer exit code.',
        );
      }
      final streams = _ptyStreams.remove(packet.streamId);
      if (streams == null) return;
      streams.exitCode.add(rawExitCode);
      unawaited(streams.close());
    } catch (error) {
      _errors.add(error);
    }
  }

  void _closePtyStreams(int streamId) {
    final streams = _ptyStreams.remove(streamId);
    if (streams != null) unawaited(streams.close());
  }

  int _allocateStreamId() {
    final id = _nextStreamId++;
    if (_nextStreamId > 0xffffffff) _nextStreamId = 1;
    return id;
  }

  int allocateStreamId() => _allocateStreamId();

  void _failPending(Object error) {
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
    for (final streamId in _ptyStreams.keys.toList()) {
      _closePtyStreams(streamId);
    }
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
    await _processEvents.close();
    await _ttsRequests.close();
    await _callSignals.close();
    await _errors.close();
    await _disconnections.close();
  }
}

const MethodChannel _cobraApiMethods = MethodChannel('orbitx/cobra_api');
const MethodChannel _androidNativeMethods = MethodChannel(
  'com.home.vpn/permission',
);
const MethodChannel _installedAppsNativeMethods = MethodChannel(
  'orbitx/installed_apps',
);
final CobraService cobraApiService = CobraService();
Future<CobraService>? _cobraApiConnection;

Future<CobraService> connectCobraApi() {
  if (!Platform.isAndroid) {
    return Future.error(
      UnsupportedError('Cobra API is only available on Android.'),
    );
  }
  if (cobraApiService.isConnected) return Future.value(cobraApiService);
  return _cobraApiConnection ??= _connectCobraApi().whenComplete(() {
    _cobraApiConnection = null;
  });
}

Future<T?> invokeCobraApiAndroid<T>(
  String operation, {
  Map<String, dynamic> arguments = const {},
  Duration timeout = const Duration(seconds: 10),
}) async {
  final service = await connectCobraApi();
  final response = await service.invokeAndroid(
    operation: operation,
    arguments: arguments,
    timeout: timeout,
  );
  final value = response['result'];
  if (value == null) return null;
  if (value is! T) {
    throw CobraException(
      'Android operation $operation returned an unexpected result type.',
    );
  }
  return value;
}

Future<T?> invokeCobraApiInstalledApps<T>(
  String operation, {
  Map<String, dynamic> arguments = const {},
}) async {
  final service = await connectCobraApi();
  final response = await service.invokeInstalledApps(
    operation: operation,
    arguments: arguments,
  );
  final value = response['result'];
  if (value == null) return null;
  if (value is! T) {
    throw CobraException(
      'Installed-app operation $operation returned an unexpected result type.',
    );
  }
  return value;
}

Future<CobraService> _connectCobraApi() async {
  final session = await _cobraApiMethods.invokeMapMethod<String, dynamic>(
    'connect',
  );
  final port = session?['port'];
  final token = session?['token'];
  if (port is! int || token is! String || token.isEmpty) {
    throw CobraException('Cobra API returned an invalid IPC session.');
  }
  cobraApiService.setCommandHandler(_handleCobraAndroidCommand);
  await cobraApiService.connectTcp(
    host: '127.0.0.1',
    port: port,
    authToken: token,
  );
  return cobraApiService;
}

Future<Map<String, dynamic>> _handleCobraAndroidCommand(
  Map<String, dynamic> command,
) async {
  const androidOperations = {
    'requestPermission',
    'stopService',
    'startFrps',
    'stopFrps',
    'startFrpc',
    'stopFrpc',
    'isFrpsRunning',
    'isFrpcRunning',
    'checkPort',
    'addAllowedApp',
    'removeAllowedApp',
  };
  const installedAppsOperations = {'getApps', 'getIcon', 'launch', 'uninstall'};
  final target = command['target'];
  final operation = command['operation'];
  if (operation is! String) {
    throw const FormatException('Android command operation must be a string.');
  }
  final rawArguments = command['arguments'];
  if (rawArguments != null && rawArguments is! Map<String, dynamic>) {
    throw const FormatException('Android command arguments must be an object.');
  }
  final arguments = rawArguments ?? const <String, dynamic>{};
  final MethodChannel channel;
  if (target == 'android' && androidOperations.contains(operation)) {
    channel = _androidNativeMethods;
  } else if (target == 'installed_apps' &&
      installedAppsOperations.contains(operation)) {
    channel = _installedAppsNativeMethods;
  } else {
    throw CobraException('unsupported Android operation: $target.$operation');
  }
  final result = await channel.invokeMethod<Object?>(operation, arguments);
  if (result is Uint8List) {
    return {'result_base64': base64Encode(result)};
  }
  return {'result': result};
}

/// Flutter owns and listens on this Unix-domain socket. The Go process is the
/// connecting client. This class accepts that connection and attaches it to
/// CobraService so all GIP packet handling remains in one place.
class CobraIpcHost {
  CobraIpcHost(this.cobra);

  final CobraService cobra;
  ServerSocket? _server;
  String? _socketPath;
  Completer<void>? _clientConnected;

  String? get socketPath => _socketPath;
  bool get hasClient => cobra.isConnected;
  Stream<GipPacket> get onTtsRequest => cobra.onTtsRequest;

  Future<String> start() async {
    if (Platform.isWindows) return '';
    if (_server != null) return _socketPath!;

    final path = '${Directory.systemTemp.path}/orbitx.sock';
    final file = File(path);
    if (file.existsSync()) {
      file.deleteSync();
    }

    _clientConnected = Completer<void>();
    final server = await ServerSocket.bind(
      InternetAddress(path, type: InternetAddressType.unix),
      0,
    );
    _server = server;
    _socketPath = path;

    server.listen(
      (Socket client) {
        try {
          // One active Go client is supported by this CobraService instance.
          cobra.attachSocket(client);
          final connected = _clientConnected;
          if (connected != null && !connected.isCompleted) {
            connected.complete();
          }
        } catch (error, stack) {
          stderr.writeln('Cobra IPC accept failed: $error\n$stack');
          client.destroy();
        }
      },
      onError: (Object error, StackTrace stack) {
        stderr.writeln('Cobra IPC server error: $error\n$stack');
        final connected = _clientConnected;
        if (connected != null && !connected.isCompleted) {
          connected.completeError(error, stack);
        }
      },
    );

    return path;
  }

  Future<void> waitForClient({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (cobra.isConnected) return;
    final connected = _clientConnected;
    if (connected == null) {
      throw StateError('Call start() before waitForClient().');
    }
    await connected.future.timeout(timeout);
  }

  Future<void> closeServer() async {
    await _server?.close();
    _server = null;
    final path = _socketPath;
    _socketPath = null;
    if (path != null) {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    }
  }
}

/// Shared Unix IPC host. Use this from the rest of the Flutter app.
final CobraService _terminalCobra = CobraService();
final CobraIpcHost cobraIpcHost = CobraIpcHost(_terminalCobra);

/// Starts Flutter's Unix socket server and returns its path for COBRA_SOCK.
Future<String> startIpc() => cobraIpcHost.start();

class IPCHelper {
  final String _androidHomeDirectory =
      '/data/data/com.sivamaniv.aran/files/home';

  IPCHelper();

  Future<Pty> start(
    String path,
    Map<String, String> environment, {
    int columns = 1,
    int rows = 1,
  }) async {
    final env = Map<String, String>.from(environment);
    env['TERM'] = 'xterm-256color';

    final homeDirectory = Platform.isAndroid
        ? _androidHomeDirectory
        : Platform.environment['HOME'] ?? Directory.current.path;

    env['HOME'] = homeDirectory;
    if (Platform.isAndroid) {
      env['PWD'] = homeDirectory;
      env['ENV'] = '$homeDirectory/.orbitx-mkshrc';
    }

    // Bind the Flutter-owned socket before launching the Go process.
    final socketPath = await startIpc();
    if (socketPath.isNotEmpty) {
      env['COBRA_SOCK'] = socketPath;
    }
    env.remove('GHOST_TTS_SOCK');

    return Pty.start(
      path,
      environment: env,
      workingDirectory: homeDirectory,
      columns: columns,
      rows: rows,
    );
  }
}

final IPCHelper ipcHelper = IPCHelper();

/// Wait until the Go process has connected to Flutter's socket.
Future<void> waitForCobraClient({
  Duration timeout = const Duration(seconds: 20),
}) => cobraIpcHost.waitForClient(timeout: timeout);

/// Shut down the listener and GIP connection. Call when the owner is disposed.
Future<void> disposeCobraIpc() async {
  await cobraIpcHost.closeServer();
  await _terminalCobra.dispose();
}
