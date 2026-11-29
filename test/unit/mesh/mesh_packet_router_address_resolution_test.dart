import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/domain/identity/peer_address_book.dart';
import 'package:offlink/domain/mesh/mesh_packet_router.dart';
import 'package:offlink/domain/protocol/offlink_message_type.dart';
import 'package:offlink/domain/protocol/offlink_packet.dart';
import 'package:offlink/domain/protocol/packet_transport.dart';

class MockPacketTransport implements PacketTransport {
  final List<({String peerId, OfflinkPacket packet})> sentPackets = [];
  final List<String> connectedPeers = [];

  @override
  Stream<OfflinkPacket> get incomingPackets => const Stream.empty();

  @override
  List<String> get connectedPeerIds => connectedPeers;

  @override
  Future<void> sendPacket({
    required String peerId,
    required OfflinkPacket packet,
  }) async {
    sentPackets.add((peerId: peerId, packet: packet));
  }
}

void main() {
  group('MeshPacketRouter Address Resolution with PeerAddressBook', () {
    late MockPacketTransport mockTransport;
    late PeerAddressBook addressBook;
    late MeshPacketRouter router;

    setUp(() {
      mockTransport = MockPacketTransport();
      addressBook = PeerAddressBook(localNodeId: 'node-local');
      router = MeshPacketRouter(
        transport: mockTransport,
        getLocalNodeId: () => 'node-local',
        peerAddressBook: addressBook,
      );
    });

    tearDown(() {
      router.dispose();
      addressBook.dispose();
    });

    test(
      'connectionRequest packet is delivered locally even if addressed to transport peerId',
      () async {
        final packet = OfflinkPacket(
          messageId: 'msg-req-1',
          senderNodeId: 'node-alice',
          recipientNodeId:
              'AA:BB:CC:DD:EE:FF', // Initiator only knows transport peerId
          messageType: OfflinkMessageType.connectionRequest,
          timestamp: DateTime.now().toUtc(),
          ttl: 1,
          payload: '{"requestId":"req-1"}',
        );

        final receivedPackets = <OfflinkPacket>[];
        final sub = router.incomingPackets.listen(receivedPackets.add);

        await router.onPacketReceived(packet, fromPeerId: 'AA:BB:CC:DD:EE:FF');
        await Future<void>.delayed(const Duration(milliseconds: 10));

        expect(receivedPackets.length, equals(1));
        expect(receivedPackets.first.messageId, equals('msg-req-1'));

        // Also verify that sender was registered in address book with fromPeerId
        expect(
          addressBook.getNodeId('AA:BB:CC:DD:EE:FF'),
          equals('node-alice'),
        );

        await sub.cancel();
      },
    );

    test(
      'sendPacket resolves recipientNodeId to transport peerId when sending',
      () async {
        addressBook.registerPeer(
          peerId: '12:34:56:78:9A:BC',
          nodeId: 'node-bob',
        );
        mockTransport.connectedPeers.add('12:34:56:78:9A:BC');

        final packet = OfflinkPacket(
          messageId: 'msg-txt-1',
          senderNodeId: 'node-local',
          recipientNodeId: 'node-bob',
          messageType: OfflinkMessageType.text,
          timestamp: DateTime.now().toUtc(),
          ttl: 4,
          payload: 'Hello Bob',
        );

        await router.sendPacket(peerId: 'node-bob', packet: packet);

        expect(mockTransport.sentPackets.length, equals(1));
        expect(
          mockTransport.sentPackets.first.peerId,
          equals('12:34:56:78:9A:BC'),
        );
        expect(
          mockTransport.sentPackets.first.packet.payload,
          equals('Hello Bob'),
        );
      },
    );
  });
}
