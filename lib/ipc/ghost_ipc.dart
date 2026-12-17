// ghost_ipc.dart
// Single-file Flutter-owned GIP IPC host + existing Cobra GIP service + Pty helper.
// The Go child process connects to Flutter's Unix socket using COBRA_SOCK.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_pty/flutter_pty.dart';

const int gipProtocolVersion = 1;
const int gipHeaderSize = 40;
const int gipMagic = 0x47495031; // GIP1
const int gipDefaultMaxPayload = 16 * 1024 * 1024;

abstract final class GipMessage {
  static const int hello = 0x0001;
  static const int welcome = 0x0002;
  static const int ping = 0x0003;
  static const int pong = 0x0004;
  static const int disconnect = 0x0005;
  static const int error = 0x0006;

  static const int command = 0x0100;
  static const int response = 0x0101;
  static const int cancel = 0x0102;

  static const int ttyOpen = 0x0200;
  static const int ttyInput = 0x0201;
  static const int ttyOutput = 0x0202;
  static const int ttyResize = 0x0203;
  static const int ttyClose = 0x0204;

  static const int ttsRequest = 0x0300;
  static const int audioStart = 0x0301;
  static const int audioPcm = 0x0302;
  static const int audioEnd = 0x0303;
  static const int audioRms = 0x0304;
  static const int audioStop = 0x0305;

  static const int processStart = 0x0400;
  static const int processStop = 0x0401;
  static const int processStatus = 0x0402;
  static const int processEvent = 0x0403;

  static const int systemEvent = 0x0500;
  static const int telemetry = 0x0600;

  static const int fileStart = 0x0700;
  static const int fileChunk = 0x0701;
  static const int fileEnd = 0x0702;

  static const int extension = 0x0800;
}

abstract final class GipFlags {
  static const int response = 1 << 0;
  static const int error = 1 << 1;
  static const int compressed = 1 << 2;
  static const int isFinal = 1 << 3;
  static const int ack = 1 << 4;
}

class GipPacket {
  GipPacket({
    required this.type,
    this.flags = 0,
    this.streamId = 0,
    this.sequence = 0,
    this.requestId = 0,
    Uint8List? data,
  }) : data = data ?? Uint8List(0);

  final int type;
  final int flags;
  final int streamId;
  final int sequence;
  final int requestId;
  final Uint8List data;

  Map<String, dynamic> json() =>
      jsonDecode(utf8.decode(data)) as Map<String, dynamic>;

  factory GipPacket.json({
    required int type,
    required Map<String, dynamic> value,
    int flags = 0,
    int streamId = 0,
    int sequence = 0,
    int requestId = 0,
  }) {
    return GipPacket(
      type: type,
      flags: flags,
      streamId: streamId,
      sequence: sequence,
      requestId: requestId,
      data: Uint8List.fromList(utf8.encode(jsonEncode(value))),
    );
  }

  Uint8List encode({int maxPayload = gipDefaultMaxPayload}) {
    if (data.length > maxPayload) {
      throw FormatException('GIP payload too large: ${data.length}');
    }
    if (type < 0 || type > 0xffff ||
        flags < 0 || flags > 0xffff ||
        streamId < 0 || streamId > 0xffffffff ||
        sequence < 0 || requestId < 0 ||
        sequence > 0x7fffffffffffffff ||
        requestId > 0x7fffffffffffffff) {
      throw FormatException('GIP header field out of range');
    }

    final out = Uint8List(gipHeaderSize + data.length);
    final h = ByteData.sublistView(out, 0, gipHeaderSize);
    h.setUint32(0, gipMagic, Endian.big);
    h.setUint8(4, gipProtocolVersion);
    h.setUint8(5, gipHeaderSize);
    h.setUint16(6, type, Endian.big);
    h.setUint16(8, flags, Endian.big);
    h.setUint16(10, 0, Endian.big);
    h.setUint32(12, streamId, Endian.big);
    h.setUint64(16, sequence, Endian.big);
    h.setUint64(24, requestId, Endian.big);
    h.setUint32(32, data.length, Endian.big);
    h.setUint32(36, 0, Endian.big);
    out.setRange(gipHeaderSize, out.length, data);
    return out;
  }

  static GipPacket decode(Uint8List header, Uint8List payload) {
    if (header.length != gipHeaderSize) {
      throw const FormatException('Invalid GIP header size');
    }
    final h = ByteData.sublistView(header);
    if (h.getUint32(0, Endian.big) != gipMagic) {
      throw const FormatException('Invalid GIP magic');
    }
    if (h.getUint8(4) != gipProtocolVersion) {
      throw FormatException('Unsupported GIP version ${h.getUint8(4)}');
    }
    if (h.getUint8(5) != gipHeaderSize) {
      throw const FormatException('Unsupported GIP header length');
    }
    if (h.getUint16(10, Endian.big) != 0 ||
        h.getUint32(36, Endian.big) != 0) {
      throw const FormatException('GIP reserved fields must be zero');
    }
    final length = h.getUint32(32, Endian.big);
    if (length != payload.length) {
      throw const FormatException('GIP payload length mismatch');
    }
    return GipPacket(
      type: h.getUint16(6, Endian.big),
      flags: h.getUint16(8, Endian.big),
      streamId: h.getUint32(12, Endian.big),
      sequence: h.getUint64(16, Endian.big),
      requestId: h.getUint64(24, Endian.big),
      data: payload,
    );
  }
}

/// Incremental stream decoder. Socket events are arbitrary byte chunks and do
/// not correspond to packet boundaries.
class GipStreamDecoder {
  GipStreamDecoder({this.maxPayload = gipDefaultMaxPayload});

  final int maxPayload;
  Uint8List _buffer = Uint8List(0);

  List<GipPacket> add(List<int> bytes) {
    if (bytes.isEmpty) return const [];
    final incoming = Uint8List.fromList(bytes);
    final joined = Uint8List(_buffer.length + incoming.length)
      ..setRange(0, _buffer.length, _buffer)
      ..setRange(_buffer.length, _buffer.length + incoming.length, incoming);
    _buffer = joined;

    final packets = <GipPacket>[];
    var offset = 0;

    while (_buffer.length - offset >= gipHeaderSize) {
      final header = Uint8List.sublistView(
        _buffer, offset, offset + gipHeaderSize,
      );
      final h = ByteData.sublistView(header);
      if (h.getUint32(0, Endian.big) != gipMagic) {
        throw const FormatException('Invalid GIP magic in stream');
      }
      final payloadLength = h.getUint32(32, Endian.big);
      if (payloadLength > maxPayload) {
        throw FormatException('GIP payload exceeds limit: $payloadLength');
      }
      final frameLength = gipHeaderSize + payloadLength;
      if (_buffer.length - offset < frameLength) break;

      final payload = Uint8List.fromList(
        _buffer.sublist(offset + gipHeaderSize, offset + frameLength),
      );
      packets.add(GipPacket.decode(
        Uint8List.fromList(header),
        payload,
      ));
      offset += frameLength;
    }

    if (offset > 0) {
      _buffer = Uint8List.fromList(_buffer.sublist(offset));
    }
    return packets;
  }
}

/// A receiver handles one or more incoming GIP message types.
abstract interface class CobraReceiver {
  bool canHandle(GipPacket packet);
  FutureOr<void> onPacket(GipPacket packet);
}

typedef CobraPacketHandler = FutureOr<void> Function(GipPacket packet);

/// Simple receiver useful for application-specific extension messages.
class CallbackReceiver implements CobraReceiver {
  CallbackReceiver(this.messageTypes, this.handler);

  final Set<int> messageTypes;
  final CobraPacketHandler handler;

  @override
  bool canHandle(GipPacket packet) => messageTypes.contains(packet.type);

  @override
  FutureOr<void> onPacket(GipPacket packet) => handler(packet);
}
