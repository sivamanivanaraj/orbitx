import 'dart:async';

import 'gip_packet.dart';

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
