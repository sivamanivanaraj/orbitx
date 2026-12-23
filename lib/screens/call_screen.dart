import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:uuid/uuid.dart';

import 'package:aran/ipc/IPC_helper.dart';
import 'package:aran/ipc/ghost_ipc.dart';

class CallScreen extends StatefulWidget {
  const CallScreen({
    super.key,
    this.incomingPacket,
    this.bufferedSignals = const [],
    this.onReady,
  });

  final GipPacket? incomingPacket;
  final List<GipPacket> bufferedSignals;
  final VoidCallback? onReady;

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  final RTCVideoRenderer _localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer _remoteRenderer = RTCVideoRenderer();
  final List<RTCIceCandidate> _pendingRemoteCandidates = [];
  final List<Map<String, dynamic>> _pendingLocalCandidates = [];
  StreamSubscription<GipPacket>? _callSubscription;
  StreamSubscription<Object>? _errorSubscription;
  Future<void>? _rendererInitialization;
  RTCPeerConnection? _peerConnection;
  MediaStream? _localStream;
  String? _callId;
  int _streamId = 0;
  String _status = 'Preparing call...';
  bool _isCaller = false;
  bool _incoming = false;
  bool _started = false;
  bool _localDescriptionSent = false;
  bool _microphoneEnabled = true;
  bool _cameraEnabled = true;
  bool _finishing = false;

  @override
  void initState() {
    super.initState();
    _incoming = widget.incomingPacket != null;
    _isCaller = !_incoming;
    if (_incoming) {
      try {
        final packet = widget.incomingPacket!;
        final payload = packet.json();
        _callId = payload['call_id'] as String?;
        _streamId = packet.streamId;
        if (_callId == null ||
            _callId!.isEmpty ||
            payload['action'] != 'offer') {
          throw const FormatException('Incoming call offer is invalid.');
        }
        _status = 'Incoming call';
      } catch (error) {
        _status = 'Invalid incoming call: $error';
      }
    } else {
      _callId = const Uuid().v4();
      _streamId = cobraApiService.allocateStreamId();
      unawaited(_startOutgoingCall());
    }
    _callSubscription = cobraApiService.onCallSignal.listen(
      (packet) => unawaited(_handleSignal(packet)),
      onError: (Object error) => _setStatus('Call signaling failed: $error'),
    );
    _errorSubscription = cobraApiService.errors.listen((error) {
      if (error.toString().contains('CALL_PEER_UNAVAILABLE')) {
        _setStatus(
          'Paired call peer is unavailable. Check that the VPN is connected.',
        );
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final buffered = List<GipPacket>.from(widget.bufferedSignals);
      for (final packet in buffered) {
        unawaited(_handleSignal(packet));
      }
      widget.onReady?.call();
    });
    _rendererInitialization = _initializeRenderers();
    unawaited(_rendererInitialization);
  }

  Future<void> _initializeRenderers() async {
    try {
      await _localRenderer.initialize();
      await _remoteRenderer.initialize();
      if (mounted) setState(() {});
    } catch (error) {
      _setStatus('Video initialization failed: $error');
    }
  }

  Future<void> _startOutgoingCall() async {
    try {
      await connectCobraApi();
      await _startMediaAndPeer();
      if (_finishing) return;
      final offer = await _peerConnection!.createOffer();
      await _peerConnection!.setLocalDescription(offer);
      await _sendDescription(GipMessage.call, 'offer', offer);
      if (_finishing) return;
      _localDescriptionSent = true;
      await _flushLocalCandidates();
      _setStatus('Calling your paired device...');
      _started = true;
    } catch (error) {
      _setStatus('Could not start call: $error');
    }
  }

  Future<void> _acceptIncomingCall() async {
    final packet = widget.incomingPacket;
    if (packet == null || _callId == null) return;
    try {
      await connectCobraApi();
      await _startMediaAndPeer();
      if (_finishing) return;
      final offer = packet.json();
      final sdp = offer['sdp'];
      if (sdp is! String || sdp.isEmpty) {
        throw const FormatException('Incoming offer has no SDP.');
      }
      await _peerConnection!.setRemoteDescription(
        RTCSessionDescription(sdp, offer['sdp_type'] as String? ?? 'offer'),
      );
      await _flushRemoteCandidates();
      final answer = await _peerConnection!.createAnswer();
      await _peerConnection!.setLocalDescription(answer);
      await _sendDescription(GipMessage.callAnswer, 'answer', answer);
      _localDescriptionSent = true;
      await _flushLocalCandidates();
      await cobraApiService.acknowledgeCallSignal(packet);
      _started = true;
      _setStatus('Connecting...');
    } catch (error) {
      _setStatus('Could not answer call: $error');
      await _sendCallAnswer('decline');
      await cobraApiService.acknowledgeCallSignal(packet);
      await _finish(sendHangup: false, pop: true);
    }
  }

  Future<void> _startMediaAndPeer() async {
    await _rendererInitialization;
    final permissions = await [
      Permission.microphone,
      Permission.camera,
    ].request();
    if (permissions.values.any((status) => !status.isGranted)) {
      throw StateError('Camera and microphone permissions are required.');
    }
    final iceServers = cobraApiService.iceServers;
    if (iceServers.isEmpty) {
      throw StateError('Cobra API did not provide STUN configuration.');
    }

    final local = await navigator.mediaDevices.getUserMedia({
      'audio': {'echoCancellation': true, 'noiseSuppression': true},
      'video': {'facingMode': 'user', 'width': 640, 'height': 360},
    });
    _localStream = local;
    _localRenderer.srcObject = local;

    final peer = await createPeerConnection({
      'iceServers': iceServers,
      'sdpSemantics': 'unified-plan',
    });
    _peerConnection = peer;
    for (final track in local.getTracks()) {
      await peer.addTrack(track, local);
    }
    peer.onTrack = (event) {
      if (event.streams.isNotEmpty) {
        _remoteRenderer.srcObject = event.streams.first;
        _setStatus('Call connected');
      }
    };
    peer.onIceCandidate = (candidate) {
      final value = candidate.toMap();
      final candidateText = value['candidate'];
      if (candidateText is! String || candidateText.isEmpty) return;
      value.removeWhere((key, _) => value[key] == null);
      if (_localDescriptionSent) {
        unawaited(_sendCandidate(value));
      } else {
        _pendingLocalCandidates.add(value);
      }
    };
    peer.onConnectionState = (state) {
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        _setStatus('Call connected');
      } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
        _setStatus('Direct connection failed. Check the VPN peer and network.');
      } else if (state ==
          RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        _setStatus('Call connection interrupted');
      }
    };
    if (mounted) setState(() {});
  }

  Future<void> _sendDescription(
    int type,
    String action,
    RTCSessionDescription description,
  ) => cobraApiService.sendCallSignal(
    type: type,
    streamId: _streamId,
    payload: {
      'call_id': _callId,
      'action': action,
      'sdp_type': description.type,
      'sdp': description.sdp,
    },
  );

  Future<void> _sendCandidate(Map<String, dynamic> candidate) =>
      cobraApiService.sendCallSignal(
        type: _isCaller ? GipMessage.call : GipMessage.callAnswer,
        streamId: _streamId,
        payload: {
          'call_id': _callId,
          'action': 'candidate',
          'candidate': candidate['candidate'],
          'sdp_mid': candidate['sdpMid'],
          'sdp_mline_index': candidate['sdpMLineIndex'],
        },
      );

  Future<void> _flushLocalCandidates() async {
    final candidates = List<Map<String, dynamic>>.from(_pendingLocalCandidates);
    _pendingLocalCandidates.clear();
    for (final candidate in candidates) {
      await _sendCandidate(candidate);
    }
  }

  Future<void> _handleSignal(GipPacket packet) async {
    if (_callId == null || packet.streamId != _streamId) return;
    try {
      final signal = packet.json();
      if (signal['call_id'] != _callId) return;
      final action = signal['action'];
      if (action == 'answer' && _isCaller) {
        final sdp = signal['sdp'];
        if (sdp is! String || sdp.isEmpty) {
          throw const FormatException('Call answer has no SDP.');
        }
        await _peerConnection?.setRemoteDescription(
          RTCSessionDescription(sdp, signal['sdp_type'] as String? ?? 'answer'),
        );
        await _flushRemoteCandidates();
        _started = true;
        _setStatus('Connecting...');
      } else if (action == 'candidate') {
        final rawCandidate = signal['candidate'];
        if (rawCandidate is! String || rawCandidate.isEmpty) return;
        final candidate = RTCIceCandidate(
          rawCandidate,
          signal['sdp_mid'] as String?,
          signal['sdp_mline_index'] as int?,
        );
        final remoteDescription = await _peerConnection?.getRemoteDescription();
        if (remoteDescription == null) {
          _pendingRemoteCandidates.add(candidate);
        } else {
          await _peerConnection?.addCandidate(candidate);
        }
      } else if (action == 'decline') {
        _setStatus('The call was declined.');
        await _finish(sendHangup: false, pop: true);
      } else if (action == 'hangup') {
        _setStatus('The call ended.');
        await _finish(sendHangup: false, pop: true);
      }
    } catch (error) {
      _setStatus('Call signaling error: $error');
    } finally {
      if (packet.requestId != 0) {
        await cobraApiService.acknowledgeCallSignal(packet);
      }
    }
  }

  Future<void> _flushRemoteCandidates() async {
    final candidates = List<RTCIceCandidate>.from(_pendingRemoteCandidates);
    _pendingRemoteCandidates.clear();
    for (final candidate in candidates) {
      await _peerConnection?.addCandidate(candidate);
    }
  }

  Future<void> _sendCallAnswer(String action) async {
    final callId = _callId;
    if (callId == null) return;
    try {
      await connectCobraApi();
      await cobraApiService.sendCallSignal(
        type: GipMessage.callAnswer,
        streamId: _streamId,
        payload: {'call_id': callId, 'action': action},
      );
    } catch (error) {
      _setStatus('Could not send call response: $error');
    }
  }

  Future<void> _finish({required bool sendHangup, required bool pop}) async {
    if (_finishing) return;
    _finishing = true;
    if (sendHangup) await _sendCallAnswer('hangup');
    await _callSubscription?.cancel();
    if (pop && mounted) Navigator.of(context).pop();
  }

  void _setStatus(String status) {
    if (!mounted) return;
    setState(() => _status = status);
  }

  @override
  void dispose() {
    if (!_finishing && _callId != null) {
      final action = _incoming && !_started ? 'decline' : 'hangup';
      unawaited(_sendCallAnswer(action));
      final packet = widget.incomingPacket;
      if (_incoming && !_started && packet != null) {
        unawaited(cobraApiService.acknowledgeCallSignal(packet));
      }
    }
    unawaited(_callSubscription?.cancel());
    unawaited(_errorSubscription?.cancel());
    unawaited(_peerConnection?.close());
    unawaited(_peerConnection?.dispose());
    unawaited(_localStream?.dispose());
    unawaited(_localRenderer.dispose());
    unawaited(_remoteRenderer.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final incomingOffer = _incoming && !_started;
    return Scaffold(
      backgroundColor: const Color(0xFF030712),
      appBar: AppBar(
        title: const Text('OrbitX Call'),
        backgroundColor: const Color(0xFF030712),
        foregroundColor: Colors.white,
      ),
      body: Column(
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (_remoteRenderer.srcObject != null)
                  RTCVideoView(
                    _remoteRenderer,
                    objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                  )
                else
                  Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.person,
                          size: 96,
                          color: Colors.white54,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          _status,
                          style: const TextStyle(color: Colors.white),
                        ),
                      ],
                    ),
                  ),
                if (_localRenderer.srcObject != null)
                  Positioned(
                    top: 16,
                    right: 16,
                    width: 120,
                    height: 170,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: RTCVideoView(
                        _localRenderer,
                        mirror: true,
                        objectFit:
                            RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(_status, style: const TextStyle(color: Colors.white70)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 28),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: incomingOffer
                  ? [
                      _CallAction(
                        icon: Icons.call_end,
                        label: 'Decline',
                        color: Colors.red,
                        onPressed: () async {
                          await _sendCallAnswer('decline');
                          final packet = widget.incomingPacket;
                          if (packet != null) {
                            await cobraApiService.acknowledgeCallSignal(packet);
                          }
                          await _finish(sendHangup: false, pop: true);
                        },
                      ),
                      const SizedBox(width: 48),
                      _CallAction(
                        icon: Icons.call,
                        label: 'Answer',
                        color: Colors.green,
                        onPressed: () => unawaited(_acceptIncomingCall()),
                      ),
                    ]
                  : [
                      _CallAction(
                        icon: _microphoneEnabled ? Icons.mic : Icons.mic_off,
                        label: 'Mic',
                        onPressed: () {
                          final enabled = !_microphoneEnabled;
                          for (final track
                              in _localStream?.getAudioTracks() ?? []) {
                            track.enabled = enabled;
                          }
                          setState(() => _microphoneEnabled = enabled);
                        },
                      ),
                      const SizedBox(width: 32),
                      _CallAction(
                        icon: Icons.call_end,
                        label: 'End',
                        color: Colors.red,
                        onPressed: () =>
                            unawaited(_finish(sendHangup: true, pop: true)),
                      ),
                      const SizedBox(width: 32),
                      _CallAction(
                        icon: _cameraEnabled
                            ? Icons.videocam
                            : Icons.videocam_off,
                        label: 'Camera',
                        onPressed: () {
                          final enabled = !_cameraEnabled;
                          for (final track
                              in _localStream?.getVideoTracks() ?? []) {
                            track.enabled = enabled;
                          }
                          setState(() => _cameraEnabled = enabled);
                        },
                      ),
                    ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CallAction extends StatelessWidget {
  const _CallAction({
    required this.icon,
    required this.label,
    required this.onPressed,
    this.color,
  });

  final IconData icon;
  final String label;
  final VoidCallback onPressed;
  final Color? color;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      IconButton.filled(
        onPressed: onPressed,
        icon: Icon(icon),
        color: Colors.white,
        style: IconButton.styleFrom(
          backgroundColor: color ?? Colors.blueGrey,
          minimumSize: const Size(58, 58),
        ),
      ),
      const SizedBox(height: 4),
      Text(label, style: const TextStyle(color: Colors.white70)),
    ],
  );
}
