import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/domain/identity/peer_address_book.dart';

void main() {
  group('PeerAddressBook', () {
    late PeerAddressBook addressBook;

    setUp(() {
      addressBook = PeerAddressBook(localNodeId: 'node-local');
    });

    tearDown(() {
      addressBook.dispose();
    });

    test('registers and resolves bidirectional peerId <-> nodeId', () {
      addressBook.registerPeer(
        peerId: '12:34:56:78:9A:BC',
        nodeId: 'node-remote-1',
        username: 'Alice',
        publicKey: 'pubkey-alice',
      );

      expect(
        addressBook.getNodeId('12:34:56:78:9A:BC'),
        equals('node-remote-1'),
      );
      expect(
        addressBook.getPeerId('node-remote-1'),
        equals('12:34:56:78:9A:BC'),
      );
      expect(addressBook.getUsername('12:34:56:78:9A:BC'), equals('Alice'));
      expect(addressBook.getUsername('node-remote-1'), equals('Alice'));
      expect(
        addressBook.getPublicKey('12:34:56:78:9A:BC'),
        equals('pubkey-alice'),
      );
      expect(addressBook.getPublicKey('node-remote-1'), equals('pubkey-alice'));
    });

    test('resolveDestinationPeerId returns mapped peerId or self', () {
      addressBook.registerPeer(peerId: 'AA:BB:CC:DD:EE:FF', nodeId: 'node-bob');

      // Resolving by nodeId gives the transport peerId
      expect(
        addressBook.resolveDestinationPeerId('node-bob'),
        equals('AA:BB:CC:DD:EE:FF'),
      );
      // Resolving by known peerId gives the peerId directly
      expect(
        addressBook.resolveDestinationPeerId('AA:BB:CC:DD:EE:FF'),
        equals('AA:BB:CC:DD:EE:FF'),
      );
      // Resolving unknown identifier falls back to itself
      expect(
        addressBook.resolveDestinationPeerId('unknown-id'),
        equals('unknown-id'),
      );
    });

    test('resolveNodeId returns mapped nodeId or self', () {
      addressBook.registerPeer(peerId: 'AA:BB:CC:DD:EE:FF', nodeId: 'node-bob');

      expect(
        addressBook.resolveNodeId('AA:BB:CC:DD:EE:FF'),
        equals('node-bob'),
      );
      expect(addressBook.resolveNodeId('node-bob'), equals('node-bob'));
      expect(addressBook.resolveNodeId('unknown-id'), equals('unknown-id'));
    });

    test('isLocal checks localNodeId, localPeerId, and broadcast wildcard', () {
      addressBook.setLocalIdentity(
        localNodeId: 'node-local',
        localPeerId: '00:11:22:33:44:55',
      );

      expect(addressBook.isLocal('node-local'), isTrue);
      expect(addressBook.isLocal('00:11:22:33:44:55'), isTrue);
      expect(addressBook.isLocal('*'), isTrue);
      expect(addressBook.isLocal(''), isTrue);
      expect(addressBook.isLocal('node-other'), isFalse);
    });

    test('unregister removes mapping cleanly', () {
      addressBook.registerPeer(
        peerId: '12:34:56:78:9A:BC',
        nodeId: 'node-alice',
      );

      expect(addressBook.getNodeId('12:34:56:78:9A:BC'), equals('node-alice'));

      addressBook.unregister('node-alice');

      expect(addressBook.getNodeId('12:34:56:78:9A:BC'), isNull);
      expect(addressBook.getPeerId('node-alice'), isNull);
    });
  });
}
