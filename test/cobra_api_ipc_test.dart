import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:aran/ipc/IPC_helper.dart';
import 'package:aran/ipc/ghost_ipc.dart';

void main() {
  test(
    'authenticated GIP session streams terminal output and exit status',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final service = CobraService();
      final helloPayload = Completer<Map<String, dynamic>>();
      Socket? acceptedSocket;

      final acceptSubscription = server.listen((socket) {
        acceptedSocket = socket;
        final decoder = GipStreamDecoder();
        socket.listen((bytes) {
          for (final packet in decoder.add(bytes)) {
            if (packet.type == GipMessage.hello) {
              helloPayload.complete(packet.json());
              socket.add(
                GipPacket.json(
                  type: GipMessage.welcome,
                  flags: GipFlags.response,
                  requestId: packet.requestId,
                  value: {
                    'server': 'test-cobra',
                    'server_version': '1',
                    'protocol_version': gipProtocolVersion,
                  },
                ).encode(),
              );
            } else if (packet.type == GipMessage.ttyOpen) {
              final packets = [
                GipPacket.json(
                  type: GipMessage.response,
                  flags: GipFlags.response,
                  streamId: packet.streamId,
                  requestId: packet.requestId,
                  value: {'process_id': 123},
                ),
                GipPacket(
                  type: GipMessage.ttyOutput,
                  streamId: packet.streamId,
                  data: Uint8List.fromList(utf8.encode('cobra output\r\n')),
                ),
                GipPacket.json(
                  type: GipMessage.processEvent,
                  flags: GipFlags.isFinal,
                  streamId: packet.streamId,
                  value: {'event': 'exit', 'exit_code': 7},
                ),
              ];
              final framed = BytesBuilder();
              for (final response in packets) {
                framed.add(response.encode());
              }
              socket.add(framed.takeBytes());
            }
          }
        });
      });

      addTearDown(() async {
        await service.dispose();
        await acceptSubscription.cancel();
        acceptedSocket?.destroy();
        await server.close();
      });

      await service.connectTcp(
        host: InternetAddress.loopbackIPv4.address,
        port: server.port,
        authToken: 'test-session-token',
      );
      expect((await helloPayload.future)['auth_token'], 'test-session-token');

      final session = await service.openPty();
      expect(session.processId, 123);
      final outputFuture = session.output.expand((chunk) => chunk).toList();
      final exitCodeFuture = session.exitCode.first;

      expect(utf8.decode(await outputFuture), 'cobra output\r\n');
      expect(await exitCodeFuture, 7);
    },
  );

  test('GIP command handler returns a correlated response', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final service = CobraService();
    final commandResponse = Completer<GipPacket>();
    Socket? acceptedSocket;

    final acceptSubscription = server.listen((socket) {
      acceptedSocket = socket;
      final decoder = GipStreamDecoder();
      socket.listen((bytes) {
        for (final packet in decoder.add(bytes)) {
          if (packet.type == GipMessage.hello) {
            socket.add(
              GipPacket.json(
                type: GipMessage.welcome,
                flags: GipFlags.response,
                requestId: packet.requestId,
                value: {'protocol_version': gipProtocolVersion},
              ).encode(),
            );
            socket.add(
              GipPacket.json(
                type: GipMessage.command,
                requestId: 91,
                value: {'target': 'android', 'operation': 'testOperation'},
              ).encode(),
            );
          } else if (packet.requestId == 91 && !commandResponse.isCompleted) {
            commandResponse.complete(packet);
          } else if (packet.type == GipMessage.command) {
            final command = packet.json();
            socket.add(
              GipPacket.json(
                type: GipMessage.response,
                flags: GipFlags.response,
                requestId: packet.requestId,
                value: command['operation'] == 'execute'
                    ? {
                        'output': 'command output',
                        'exit_code': 0,
                        'timed_out': false,
                        'truncated': false,
                      }
                    : {'result': 'nativeResult'},
              ).encode(),
            );
          }
        }
      });
    });

    addTearDown(() async {
      await service.dispose();
      await acceptSubscription.cancel();
      acceptedSocket?.destroy();
      await server.close();
    });

    service.setCommandHandler(
      (command) async => {'result': command['operation']},
    );
    await service.connectTcp(
      host: InternetAddress.loopbackIPv4.address,
      port: server.port,
      authToken: 'test-session-token',
    );

    final response = await commandResponse.future.timeout(
      const Duration(seconds: 2),
    );
    expect(response.type, GipMessage.response);
    expect(response.flags & GipFlags.response, isNot(0));
    expect(response.json(), {'result': 'testOperation'});

    expect(await service.invokeAndroid(operation: 'testOperation'), {
      'result': 'nativeResult',
    });
    expect(await service.executeShellCommand('echo test'), {
      'output': 'command output',
      'exit_code': 0,
      'timed_out': false,
      'truncated': false,
    });
  });

  test(
    'GIP call signaling carries ICE configuration and can be acknowledged',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final service = CobraService();
      final callSignal = Completer<GipPacket>();
      final acknowledgement = Completer<GipPacket>();
      final signalSubscription = service.onCallSignal.listen(
        callSignal.complete,
      );
      Socket? acceptedSocket;

      final acceptSubscription = server.listen((socket) {
        acceptedSocket = socket;
        final decoder = GipStreamDecoder();
        socket.listen((bytes) {
          for (final packet in decoder.add(bytes)) {
            if (packet.type == GipMessage.hello) {
              final frames = BytesBuilder()
                ..add(
                  GipPacket.json(
                    type: GipMessage.welcome,
                    flags: GipFlags.response,
                    requestId: packet.requestId,
                    value: {
                      'protocol_version': gipProtocolVersion,
                      'ice_servers': [
                        {
                          'urls': ['stun:stun.example.test:3478'],
                        },
                      ],
                    },
                  ).encode(),
                )
                ..add(
                  GipPacket.json(
                    type: GipMessage.call,
                    streamId: 7,
                    requestId: 77,
                    value: {
                      'call_id': 'call-7',
                      'action': 'offer',
                      'sdp_type': 'offer',
                      'sdp': 'test-sdp',
                    },
                  ).encode(),
                );
              socket.add(frames.takeBytes());
            } else if (packet.type == GipMessage.response &&
                packet.requestId == 77 &&
                !acknowledgement.isCompleted) {
              acknowledgement.complete(packet);
            }
          }
        });
      });

      addTearDown(() async {
        await service.dispose();
        await signalSubscription.cancel();
        await acceptSubscription.cancel();
        acceptedSocket?.destroy();
        await server.close();
      });

      await service.connectTcp(
        host: InternetAddress.loopbackIPv4.address,
        port: server.port,
        authToken: 'test-session-token',
      );

      expect(service.iceServers, [
        {
          'urls': ['stun:stun.example.test:3478'],
        },
      ]);
      final offer = await callSignal.future.timeout(const Duration(seconds: 2));
      expect(offer.type, GipMessage.call);
      expect(offer.streamId, 7);
      expect(offer.json()['call_id'], 'call-7');
      await service.acknowledgeCallSignal(offer);
      final ack = await acknowledgement.future.timeout(
        const Duration(seconds: 2),
      );
      expect(ack.requestId, 77);
      expect(ack.json()['accepted'], isTrue);
    },
  );
}
