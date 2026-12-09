import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/bluetooth/ble_packet_channel.dart';
import 'package:offlink/bluetooth/ble_packet_framer.dart';
import 'package:offlink/bluetooth/ble_packet_transport.dart';
import 'package:offlink/bluetooth/ble_peripheral_packet_channel.dart';
import 'package:offlink/bluetooth/flutter_blue_plus_device_connection.dart';
import 'package:offlink/domain/mesh/mesh_packet_router.dart';
import 'package:offlink/domain/protocol/offlink_message_type.dart';
import 'package:offlink/domain/protocol/offlink_packet.dart';

class _ConfigurableCentralChannel implements BlePacketChannel {
  _ConfigurableCentralChannel({this.maxPayloadBytes = 509});

  final StreamController<Uint8List> _incoming =
      StreamController<Uint8List>.broadcast();
  final StreamController<void> _disconnected =
      StreamController<void>.broadcast();

  final List<Uint8List> sentFrames = <Uint8List>[];
  @override
  int maxPayloadBytes;
  bool _ready = false;
  bool _disposed = false;
  bool failNextWrite = false;
  Completer<void>? writeGate;

  @override
  Stream<Uint8List> get incomingPackets => _incoming.stream;

  @override
  Stream<void> get disconnected => _disconnected.stream;

  @override
  bool get isReady => _ready && !_disposed;

  @override
  Future<void> initialize() async {
    _ready = true;
  }

  @override
  Future<void> sendBytes(Uint8List data) async {
    if (!isReady) {
      throw StateError('Channel disconnected');
    }
    if (writeGate != null) {
      await writeGate!.future;
    }
    if (failNextWrite) {
      _ready = false;
      throw StateError('Simulated BLE write failure');
    }
    sentFrames.add(data);
  }

  @override
  Future<void> sendText(String value) async {
    await sendBytes(Uint8List.fromList(utf8.encode(value)));
  }

  void emitRaw(Uint8List frame) {
    if (!_incoming.isClosed) {
      _incoming.add(frame);
    }
  }

  void simulateDisconnect() {
    _ready = false;
    if (!_disconnected.isClosed) {
      _disconnected.add(null);
    }
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _ready = false;
    await _incoming.close();
    await _disconnected.close();
  }
}

class _ConfigurablePeripheralChannel implements BlePeripheralPacketChannel {
  _ConfigurablePeripheralChannel({this.maxPayloadBytes = 509});

  final StreamController<Uint8List> _incoming =
      StreamController<Uint8List>.broadcast();
  final StreamController<bool> _subs = StreamController<bool>.broadcast();

  final List<Uint8List> sentFrames = <Uint8List>[];
  @override
  int maxPayloadBytes;
  bool _subscribed = true;
  bool _disposed = false;

  @override
  Stream<Uint8List> get incomingData => _incoming.stream;

  @override
  bool get isSubscribed => _subscribed && !_disposed;

  @override
  Stream<bool> get subscriptionChanges => _subs.stream;

  void setSubscribed(bool value) {
    _subscribed = value;
    if (!_subs.isClosed) {
      _subs.add(value);
    }
  }

  @override
  Future<void> sendData(Uint8List data) async {
    if (!isSubscribed) {
      throw const BlePeripheralNotSubscribedException();
    }
    sentFrames.add(data);
  }

  void emitRaw(Uint8List frame) {
    if (!_incoming.isClosed) {
      _incoming.add(frame);
    }
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _subscribed = false;
    await _incoming.close();
    await _subs.close();
  }
}

Uint8List _jsonBytes(int totalLength) {
  final prefix = '{"t":"';
  final suffix = '"}';
  final fillLen = totalLength - prefix.length - suffix.length;
  return Uint8List.fromList(utf8.encode('$prefix${'a' * fillLen}$suffix'));
}

OfflinkPacket _makePacket({
  required String id,
  OfflinkMessageType type = OfflinkMessageType.text,
  String sender = 'node-a',
  String recipient = 'node-b',
  String payload = 'hello',
}) {
  return OfflinkPacket(
    version: 1,
    messageId: id,
    senderNodeId: sender,
    recipientNodeId: recipient,
    messageType: type,
    timestamp: DateTime.utc(2026, 12, 9, 8, 0),
    ttl: 3,
    payload: payload,
  );
}

void main() {
  group('BlePacketChunker & BlePacketReassembler', () {
    test('MTU 23 fallback and MTU 512 payload calculation', () {
      expect(BleFramingConstants.maxPayloadForMtu(23), equals(20));
      expect(BleFramingConstants.maxPayloadForMtu(10), equals(20));
      expect(BleFramingConstants.maxPayloadForMtu(185), equals(182));
      expect(BleFramingConstants.maxPayloadForMtu(512), equals(509));
      expect(BleFramingConstants.maxPayloadForMtu(1024), equals(509));
    });

    test('unchunked JSON fast path for payloads <= MTU - 3', () {
      final chunker = BlePacketChunker();
      final reassembler = BlePacketReassembler();

      final exact20 = _jsonBytes(20);
      final frames20 = chunker.chunk(exact20, maxPayloadBytes: 20);
      expect(frames20, hasLength(1));
      expect(frames20.single, equals(exact20));
      expect(
        reassembler.ingest('central:p1', frames20.single),
        equals(exact20),
      );

      final exact509 = _jsonBytes(509);
      final frames509 = chunker.chunk(exact509, maxPayloadBytes: 509);
      expect(frames509, hasLength(1));
      expect(
        reassembler.ingest('central:p1', frames509.single),
        equals(exact509),
      );

      reassembler.dispose();
    });

    test(
      '16 KB packet transfer succeeds at minimum MTU 23 (3277 chunks) and MTU 512 (34 chunks)',
      () {
        final chunker = BlePacketChunker();
        final reassembler = BlePacketReassembler();
        final payload16k = _jsonBytes(BleFramingConstants.maxPacketBytes);

        // Minimum MTU 23 -> 20-byte ATT payload -> 5 bytes data/chunk -> 3277 chunks
        final minMtuFrames = chunker.chunk(payload16k, maxPayloadBytes: 20);
        expect(minMtuFrames, hasLength(3277));
        for (final f in minMtuFrames) {
          expect(f.length, lessThanOrEqualTo(20));
        }

        Uint8List? assembledMin;
        for (final f in minMtuFrames) {
          assembledMin = reassembler.ingest('central:min', f);
        }
        expect(assembledMin, equals(payload16k));

        // MTU 512 -> 509-byte ATT payload -> 494 bytes data/chunk -> 34 chunks
        final maxMtuFrames = chunker.chunk(payload16k, maxPayloadBytes: 509);
        expect(maxMtuFrames, hasLength(34));
        for (final f in maxMtuFrames) {
          expect(f.length, lessThanOrEqualTo(509));
        }

        Uint8List? assembledMax;
        for (final f in maxMtuFrames) {
          assembledMax = reassembler.ingest('central:max', f);
        }
        expect(assembledMax, equals(payload16k));

        // Reject > 16 KB before chunking
        final oversized = _jsonBytes(BleFramingConstants.maxPacketBytes + 1);
        expect(
          () => chunker.chunk(oversized, maxPayloadBytes: 509),
          throwsArgumentError,
        );

        reassembler.dispose();
      },
    );

    test(
      'handles out-of-order and duplicate chunks, and ignores trailing duplicates',
      () {
        final chunker = BlePacketChunker();
        final reassembler = BlePacketReassembler();
        final data = _jsonBytes(1200);
        final frames = chunker.chunk(data, maxPayloadBytes: 509);
        expect(frames, hasLength(3));

        // Deliver out of order with duplicates: 2, 0, 2, 1
        expect(reassembler.ingest('central:p1', frames[2]), isNull);
        expect(reassembler.ingest('central:p1', frames[0]), isNull);
        expect(reassembler.ingest('central:p1', frames[2]), isNull);
        final completed = reassembler.ingest('central:p1', frames[1]);
        expect(completed, equals(data));

        // Trailing duplicate after completion is ignored cleanly
        expect(reassembler.ingest('central:p1', frames[2]), isNull);
        expect(reassembler.activeAssemblyCount, equals(0));
        expect(reassembler.totalBufferedBytes, equals(0));

        reassembler.dispose();
      },
    );

    test(
      'rejects invalid headers, versions, out-of-bounds chunks, and mismatched totalChunks',
      () {
        final chunker = BlePacketChunker();
        final reassembler = BlePacketReassembler();

        // Too short / wrong magic / wrong version
        expect(
          reassembler.ingest('s', Uint8List.fromList([0x4F, 0x4C, 0x01])),
          isNull,
        );
        expect(
          reassembler.ingest('s', Uint8List.fromList(List.filled(20, 0x00))),
          isNull,
        );

        final badVer = Uint8List.fromList(List.filled(20, 0x01));
        badVer[0] = 0x4F;
        badVer[1] = 0x4C;
        badVer[2] = 0x02;
        expect(reassembler.ingest('s', badVer), isNull);

        // totalChunks == 0 or > maxChunksPerTransfer or chunkIndex >= totalChunks
        final frames = chunker.chunk(_jsonBytes(100), maxPayloadBytes: 50);
        final badZeroTotal = Uint8List.fromList(frames[0]);
        badZeroTotal[13] = 0;
        badZeroTotal[14] = 0;
        expect(reassembler.ingest('s', badZeroTotal), isNull);

        final badTooManyTotal = Uint8List.fromList(frames[0]);
        badTooManyTotal[13] = 0xFF;
        badTooManyTotal[14] = 0xFF;
        expect(reassembler.ingest('s', badTooManyTotal), isNull);

        // Start valid assembly, then inject mismatched totalChunks for same transferId
        expect(reassembler.ingest('s', frames[0]), isNull);
        final mismatched = Uint8List.fromList(frames[1]);
        mismatched[14] = frames.length + 1;
        expect(reassembler.ingest('s', mismatched), isNull);
        expect(reassembler.activeAssemblyCount, equals(1));

        reassembler.dispose();
      },
    );

    test(
      '10s inactivity timeout purges stalled assembly and duplicate chunks do not extend it',
      () {
        var now = DateTime.utc(2026, 12, 9, 9, 0, 0);
        final chunker = BlePacketChunker();
        final reassembler = BlePacketReassembler(clock: () => now);
        final frames = chunker.chunk(_jsonBytes(1000), maxPayloadBytes: 509);

        expect(reassembler.ingest('central:p1', frames[0]), isNull);
        expect(reassembler.activeAssemblyCount, equals(1));

        // Duplicate chunk at +8s must NOT extend lastNewChunkAt
        now = now.add(const Duration(seconds: 8));
        expect(reassembler.ingest('central:p1', frames[0]), isNull);
        expect(reassembler.activeAssemblyCount, equals(1));

        // At +11s from initial chunk (3s after duplicate), inactivity timeout fires
        now = now.add(const Duration(seconds: 3));
        expect(reassembler.purgeExpired(), equals(1));
        expect(reassembler.activeAssemblyCount, equals(0));
        expect(reassembler.totalBufferedBytes, equals(0));

        reassembler.dispose();
      },
    );

    test(
      'hard lifetime bounds slow-drip transfer while allowing valid 16 KB @ MTU 23',
      () {
        var now = DateTime.utc(2026, 12, 9, 9, 0, 0);
        final chunker = BlePacketChunker();
        final reassembler = BlePacketReassembler(clock: () => now);

        // 3-chunk transfer -> hardLifetime = min 15s.
        // Drip 1 new chunk every 8s (never hitting 10s inactivity), purged at 16s!
        final smallFrames = chunker.chunk(
          _jsonBytes(1200),
          maxPayloadBytes: 509,
        );
        expect(reassembler.ingest('central:drip', smallFrames[0]), isNull);

        now = now.add(const Duration(seconds: 8));
        expect(reassembler.ingest('central:drip', smallFrames[1]), isNull);
        expect(reassembler.activeAssemblyCount, equals(1));

        now = now.add(const Duration(seconds: 8)); // total 16s > 15s hard cap
        expect(reassembler.purgeExpired(), equals(1));
        expect(reassembler.activeAssemblyCount, equals(0));

        // Valid 16 KB transfer @ MTU 23 (~98s) succeeds well within 180s hard cap
        final largeFrames = chunker.chunk(
          _jsonBytes(BleFramingConstants.maxPacketBytes),
          maxPayloadBytes: 20,
        );
        Uint8List? result;
        for (var i = 0; i < largeFrames.length; i++) {
          now = now.add(
            const Duration(milliseconds: 30),
          ); // 3277 * 30ms ≈ 98.3s
          result = reassembler.ingest('central:valid16k', largeFrames[i]);
        }
        expect(result, isNotNull);
        expect(result!.length, equals(BleFramingConstants.maxPacketBytes));

        reassembler.dispose();
      },
    );

    test('enforces per-source and global assembly and memory limits', () {
      final chunker = BlePacketChunker();
      final reassembler = BlePacketReassembler();

      // Exceed per-source cap (8): 10 distinct transfers on same source -> capped at 8
      for (var i = 0; i < 10; i++) {
        final frames = chunker.chunk(_jsonBytes(1000), maxPayloadBytes: 509);
        reassembler.ingest('central:p1', frames[0]);
      }
      expect(reassembler.activeAssemblyCountForSource('central:p1'), equals(8));

      // Exceed global cap (16) across multiple sources -> capped at 16
      for (var s = 2; s <= 5; s++) {
        for (var i = 0; i < 4; i++) {
          final frames = chunker.chunk(_jsonBytes(1000), maxPayloadBytes: 509);
          reassembler.ingest('central:p$s', frames[0]);
        }
      }
      expect(reassembler.activeAssemblyCount, equals(16));
      expect(
        reassembler.totalBufferedBytes,
        lessThanOrEqualTo(BleFramingConstants.maxAggregateReassemblyMemory),
      );

      reassembler.dispose();
    });
  });

  group('BlePacketTransport Framing, Priority Scheduler & Mesh Compatibility', () {
    test(
      'ACK interleaves between chunks of Normal transfer and anti-starvation progresses Normal',
      () async {
        final channel = _ConfigurableCentralChannel(maxPayloadBytes: 200);
        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (_) => channel,
          ),
        );
        await transport.initializePeer('AA:BB:CC:DD:EE:01');

        final gate = Completer<void>();
        channel.writeGate = gate;

        // Enqueue 1 large Normal-priority packet (multiple chunks)
        final largePacket = _makePacket(
          id: 'data-1',
          type: OfflinkMessageType.encrypted,
          payload: 'x' * 700,
        );
        final dataFuture = transport.sendPacket(
          peerId: 'AA:BB:CC:DD:EE:01',
          packet: largePacket,
        );

        // Enqueue 5 High-priority ACKs while Normal transfer is gated on chunk 0
        final ackFutures = <Future<void>>[];
        for (var i = 0; i < 5; i++) {
          ackFutures.add(
            transport.sendPacket(
              peerId: 'AA:BB:CC:DD:EE:01',
              packet: _makePacket(
                id: 'ack-$i',
                type: OfflinkMessageType.acknowledgement,
                payload: 'msg-$i',
              ),
            ),
          );
        }

        // Release gate
        channel.writeGate = null;
        gate.complete();
        await Future.wait([dataFuture, ...ackFutures]);

        // Frame 0: chunk 0 of Normal (was already popped before gate).
        // Next 4 frames: ack-0..ack-3 (maxConsecutiveHigh = 4).
        // Next frame: chunk 1 of Normal (anti-starvation!).
        // Then ack-4, then remaining Normal chunks.
        expect(utf8.decode(channel.sentFrames[1]), contains('"ack-0"'));
        expect(utf8.decode(channel.sentFrames[4]), contains('"ack-3"'));
        expect(channel.sentFrames[5][0], equals(BleFramingConstants.magic0));
        expect(utf8.decode(channel.sentFrames[6]), contains('"ack-4"'));

        // Reassemble all sent frames on receiver and confirm Normal packet is intact
        final reassembler = BlePacketReassembler();
        final decodedIds = <String>[];
        for (final frame in channel.sentFrames) {
          final assembled = reassembler.ingest('central:rx', frame);
          if (assembled != null) {
            decodedIds.add(
              OfflinkPacket.decode(utf8.decode(assembled)).messageId,
            );
          }
        }
        expect(decodedIds, containsAll(['data-1', 'ack-0', 'ack-4']));

        reassembler.dispose();
        await transport.dispose();
      },
    );

    test(
      'concurrent chunked transfers from different peers reassemble cleanly without corruption',
      () async {
        final channels = <String, _ConfigurableCentralChannel>{};
        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (BluetoothDevice d) {
              final ch = _ConfigurableCentralChannel(maxPayloadBytes: 120);
              channels[d.remoteId.str] = ch;
              return ch;
            },
          ),
        );
        await transport.initializePeer('AA:BB:CC:DD:EE:01');
        await transport.initializePeer('AA:BB:CC:DD:EE:02');

        final received = <OfflinkPacket>[];
        final sub = transport.incomingPackets.listen(received.add);

        final chunker = BlePacketChunker();
        final pkt1 = _makePacket(id: 'p1', sender: 'n1', payload: 'A' * 400);
        final pkt2 = _makePacket(id: 'p2', sender: 'n2', payload: 'B' * 400);
        final frames1 = chunker.chunk(
          Uint8List.fromList(utf8.encode(pkt1.encode())),
          maxPayloadBytes: 120,
        );
        final frames2 = chunker.chunk(
          Uint8List.fromList(utf8.encode(pkt2.encode())),
          maxPayloadBytes: 120,
        );

        // Interleave chunks from peer 1 and peer 2
        final maxLen = frames1.length > frames2.length
            ? frames1.length
            : frames2.length;
        for (var i = 0; i < maxLen; i++) {
          if (i < frames1.length) {
            channels['AA:BB:CC:DD:EE:01']!.emitRaw(frames1[i]);
          }
          if (i < frames2.length) {
            channels['AA:BB:CC:DD:EE:02']!.emitRaw(frames2[i]);
          }
        }
        await Future<void>.delayed(Duration.zero);

        expect(received.map((p) => p.messageId), containsAll(['p1', 'p2']));
        expect(
          received.firstWhere((p) => p.messageId == 'p1').payload,
          equals('A' * 400),
        );
        expect(
          received.firstWhere((p) => p.messageId == 'p2').payload,
          equals('B' * 400),
        );

        await sub.cancel();
        await transport.dispose();
      },
    );

    test(
      'failed write and disconnect abort queued transfers and clear reassembly state',
      () async {
        final channel = _ConfigurableCentralChannel(maxPayloadBytes: 100);
        final reassembler = BlePacketReassembler();
        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (_) => channel,
          ),
          reassembler: reassembler,
        );
        await transport.initializePeer('AA:BB:CC:DD:EE:03');

        // Partial chunk received from peer
        final chunker = BlePacketChunker();
        final partialFrames = chunker.chunk(
          _jsonBytes(400),
          maxPayloadBytes: 100,
        );
        channel.emitRaw(partialFrames[0]);
        await Future<void>.delayed(Duration.zero);
        expect(reassembler.activeAssemblyCount, equals(1));

        // Write fails -> disconnects & clears partial reassembly
        channel.failNextWrite = true;
        await expectLater(
          () => transport.sendPacket(
            peerId: 'AA:BB:CC:DD:EE:03',
            packet: _makePacket(id: 'fail-1', payload: 'z' * 300),
          ),
          throwsStateError,
        );
        await Future<void>.delayed(Duration.zero);
        expect(reassembler.activeAssemblyCount, equals(0));

        await transport.dispose();
      },
    );

    test(
      'encrypted packet reassembly and MeshPacketRouter relay compatibility',
      () async {
        final centralChannel = _ConfigurableCentralChannel(
          maxPayloadBytes: 150,
        );
        final peripheralChannel = _ConfigurablePeripheralChannel(
          maxPayloadBytes: 150,
        );
        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (_) => centralChannel,
          ),
          peripheralChannel: peripheralChannel,
        );
        await transport.initializePeer('AA:BB:CC:DD:EE:04');

        final router = MeshPacketRouter(
          transport: transport,
          getLocalNodeId: () => 'node-relay',
        );

        final inbound = <OfflinkPacket>[];
        final forwarded = <OfflinkPacket>[];
        final sub1 = router.incomingPackets.listen(inbound.add);
        final sub2 = router.forwardedPackets.listen(forwarded.add);

        // Encrypted packet chunked over peripheral channel addressed to another node -> relayed over centralChannel
        final encryptedRelayPkt = _makePacket(
          id: 'enc-relay-1',
          type: OfflinkMessageType.encrypted,
          sender: 'node-alice',
          recipient: 'node-bob',
          payload: jsonEncode({
            'nonce': 'n',
            'ciphertext': 'c' * 500,
            'mac': 'm',
          }),
        );
        final chunker = BlePacketChunker();
        final relayFrames = chunker.chunk(
          Uint8List.fromList(utf8.encode(encryptedRelayPkt.encode())),
          maxPayloadBytes: 150,
        );
        expect(relayFrames.length, greaterThan(1));

        for (final f in relayFrames) {
          peripheralChannel.emitRaw(f);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(inbound, isEmpty);
        expect(forwarded, hasLength(1));
        expect(forwarded.single.messageId, equals('enc-relay-1'));
        expect(centralChannel.sentFrames.length, greaterThan(1));

        // Reassemble what centralChannel sent and verify ciphertext payload is preserved
        final rxReassembler = BlePacketReassembler();
        Uint8List? reassembled;
        for (final f in centralChannel.sentFrames) {
          reassembled = rxReassembler.ingest('central:relay', f);
        }
        expect(reassembled, isNotNull);
        final relayed = OfflinkPacket.decode(utf8.decode(reassembled!));
        expect(relayed.messageType, equals(OfflinkMessageType.encrypted));
        expect(relayed.payload, equals(encryptedRelayPkt.payload));

        rxReassembler.dispose();
        await sub1.cancel();
        await sub2.cancel();
        router.dispose();
        await transport.dispose();
      },
    );
  });
}
