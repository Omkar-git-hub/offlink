import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/bluetooth/ble_packet_channel.dart';
import 'package:offlink/bluetooth/ble_packet_transport.dart';
import 'package:offlink/bluetooth/flutter_blue_plus_device_connection.dart';
import 'package:offlink/domain/identity/peer_address_book.dart';
import 'package:offlink/domain/mesh/mesh_packet_router.dart';
import 'package:offlink/domain/protocol/offlink_message_type.dart';
import 'package:offlink/domain/protocol/offlink_packet.dart';
import 'package:offlink/domain/protocol/packet_codec.dart';
import 'package:offlink/domain/queue/queued_packet.dart';
import 'package:offlink/domain/queue/store_and_forward_manager.dart';
import 'package:offlink/domain/queue/store_and_forward_repository.dart';

class _FakeBlePacketChannel implements BlePacketChannel {
  final StreamController<Uint8List> _incomingController =
      StreamController<Uint8List>.broadcast();
  final StreamController<void> _disconnectedController =
      StreamController<void>.broadcast();

  final List<Uint8List> sentBytesList = <Uint8List>[];
  bool _ready = false;

  @override
  Stream<Uint8List> get incomingPackets => _incomingController.stream;

  @override
  Stream<void> get disconnected => _disconnectedController.stream;

  @override
  bool get isReady => _ready;

  @override
  int get maxPayloadBytes => 509;

  @override
  Future<void> initialize() async {
    _ready = true;
  }

  @override
  Future<void> sendBytes(Uint8List data) async {
    if (!_ready) {
      throw StateError('Channel not ready');
    }
    sentBytesList.add(data);
  }

  @override
  Future<void> sendText(String value) async {
    await sendBytes(Uint8List.fromList(utf8.encode(value)));
  }

  void emitIncomingPacket(OfflinkPacket packet) {
    final encoded = const PacketCodec().encode(packet);
    _incomingController.add(Uint8List.fromList(utf8.encode(encoded)));
  }

  @override
  Future<void> dispose() async {
    _ready = false;
    await _incomingController.close();
    await _disconnectedController.close();
  }
}

class _FakeDeviceConnection extends FlutterBluePlusDeviceConnection {
  const _FakeDeviceConnection(this.channels);

  final Map<String, _FakeBlePacketChannel> channels;

  @override
  Future<BlePacketChannel> createPacketChannel(String peerId) async {
    return channels[peerId] ?? (throw StateError('Unknown peer $peerId'));
  }
}

class _InMemoryStoreAndForwardRepo implements StoreAndForwardRepository {
  final Map<String, QueuedPacket> _store = <String, QueuedPacket>{};

  @override
  Future<void> enqueuePacket(QueuedPacket packet) async {
    _store[packet.id] = packet;
  }

  @override
  Future<QueuedPacket?> getPacket(String id) async => _store[id];

  @override
  Future<List<QueuedPacket>> getPendingPackets({
    String? recipientNodeId,
    int limit = 50,
  }) async {
    return _store.values
        .where(
          (p) =>
              p.status == QueuedPacketStatus.pending &&
              (recipientNodeId == null || p.recipientNodeId == recipientNodeId),
        )
        .take(limit)
        .toList();
  }

  @override
  Future<int> getQueueSize() async => _store.length;

  @override
  Future<int> pruneExpired({
    Duration maxAge = const Duration(hours: 24),
    int maxQueueSize = 200,
  }) async => 0;

  @override
  Future<void> removePacket(String id) async {
    _store.remove(id);
  }

  @override
  Future<void> updatePacketStatus(
    String id,
    QueuedPacketStatus status, {
    int? retryCount,
    DateTime? nextAttemptAt,
    int? ttl,
  }) async {
    final existing = _store[id];
    if (existing == null) return;
    _store[id] = existing.copyWith(
      status: status,
      retryCount: retryCount,
      nextAttemptAt: nextAttemptAt,
      ttl: ttl,
    );
  }
}

void main() {
  group('Multi-hop BLE Mesh & Store-and-Forward Integration', () {
    late Map<String, _FakeBlePacketChannel> channels;
    late BlePacketTransport transport;
    late PeerAddressBook addressBook;
    late MeshPacketRouter router;
    late _InMemoryStoreAndForwardRepo safRepo;
    late StoreAndForwardManager safManager;

    setUp(() {
      channels = {
        'AA:AA:AA:AA:AA:AA': _FakeBlePacketChannel(),
        'CC:CC:CC:CC:CC:CC': _FakeBlePacketChannel(),
      };
      transport = BlePacketTransport(
        deviceConnection: _FakeDeviceConnection(channels),
      );
      addressBook = PeerAddressBook(localNodeId: 'node-bob');
      router = MeshPacketRouter(
        transport: transport,
        getLocalNodeId: () => 'node-bob',
        peerAddressBook: addressBook,
        incomingPacketsWithSource: transport.incomingPacketsWithSource,
      );
      safRepo = _InMemoryStoreAndForwardRepo();
      safManager = StoreAndForwardManager(
        repository: safRepo,
        transport: transport,
        routingTable: router.routingTable,
        getLocalNodeId: () => 'node-bob',
        getConnectedPeerIds: () => transport.connectedPeerIds,
        peerAddressBook: addressBook,
      );
      router.storeAndForwardManager = safManager;
    });

    tearDown(() async {
      safManager.stop();
      router.dispose();
      await transport.dispose();
      addressBook.dispose();
    });

    test(
      'relay does not echo to incoming BLE MAC when destination is offline and flushes when destination connects',
      () async {
        await transport.initializePeer('AA:AA:AA:AA:AA:AA');
        router.addDirectNeighbor('AA:AA:AA:AA:AA:AA');

        final packetFromAliceToCharlie = OfflinkPacket(
          messageId: 'msg-a-to-c-1',
          senderNodeId: 'node-alice',
          recipientNodeId: 'node-charlie',
          messageType: OfflinkMessageType.encrypted,
          timestamp: DateTime.now().toUtc(),
          ttl: 4,
          payload: 'ciphertext-1',
        );

        channels['AA:AA:AA:AA:AA:AA']!.emitIncomingPacket(
          packetFromAliceToCharlie,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        // 1. Alice's BLE MAC should NOT receive an echoed copy of her own packet.
        expect(channels['AA:AA:AA:AA:AA:AA']!.sentBytesList, isEmpty);

        // 2. PeerAddressBook and RoutingTable should learn Alice's MAC <-> nodeId.
        expect(addressBook.getNodeId('AA:AA:AA:AA:AA:AA'), 'node-alice');
        expect(
          router.routingTable.getRoute('node-alice')?.nextHopPeerId,
          'AA:AA:AA:AA:AA:AA',
        );

        // 3. Packet should be enqueued in StoreAndForwardManager for node-charlie.
        final queued = await safRepo.getPacket('msg-a-to-c-1');
        expect(queued, isNotNull);
        expect(queued!.ttl, 3);
        expect(queued.status, QueuedPacketStatus.pending);

        // 4. Later Charlie connects with BLE MAC CC:CC:CC:CC:CC:CC and maps node-charlie.
        await transport.initializePeer('CC:CC:CC:CC:CC:CC');
        addressBook.registerPeer(
          peerId: 'CC:CC:CC:CC:CC:CC',
          nodeId: 'node-charlie',
        );
        router.addDirectNeighbor('CC:CC:CC:CC:CC:CC');
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(channels['CC:CC:CC:CC:CC:CC']!.sentBytesList.length, 1);

        final decoded = const PacketCodec().decode(
          utf8.decode(channels['CC:CC:CC:CC:CC:CC']!.sentBytesList.single),
        );
        expect(decoded.messageId, 'msg-a-to-c-1');
        expect(decoded.ttl, 2);
      },
    );

    test(
      'multi-hop forwarded packet does not overwrite relay PeerAddressBook entry',
      () async {
        await transport.initializePeer('AA:AA:AA:AA:AA:AA');
        addressBook.registerPeer(
          peerId: 'AA:AA:AA:AA:AA:AA',
          nodeId: 'node-relay-alpha',
        );

        final forwardedPacketFromOrigin = OfflinkPacket(
          messageId: 'msg-origin-to-bob',
          senderNodeId: 'node-origin-zulu',
          recipientNodeId: 'node-bob',
          messageType: OfflinkMessageType.text,
          timestamp: DateTime.now().toUtc(),
          ttl: 3, // already decremented by relay (< defaultTtl 4)
          payload: 'hello bob via alpha',
        );

        channels['AA:AA:AA:AA:AA:AA']!.emitIncomingPacket(
          forwardedPacketFromOrigin,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        // Relay's mapping must remain node-relay-alpha, not overwritten by node-origin-zulu.
        expect(addressBook.getNodeId('AA:AA:AA:AA:AA:AA'), 'node-relay-alpha');
        // Reverse route to origin must point via relay MAC AA:AA:AA:AA:AA:AA with hopCount 2.
        final routeToOrigin = router.routingTable.getRoute('node-origin-zulu');
        expect(routeToOrigin, isNotNull);
        expect(routeToOrigin!.nextHopPeerId, 'AA:AA:AA:AA:AA:AA');
        expect(routeToOrigin.hopCount, 2);
      },
    );
  });
}
