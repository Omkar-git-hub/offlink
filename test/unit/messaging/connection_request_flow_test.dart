import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/core/identity/node_id_generator.dart';
import 'package:offlink/crypto/identity/identity_key_service.dart';
import 'package:offlink/crypto/session/secure_session_service.dart';
import 'package:offlink/domain/identity/identity_initialization_service.dart';
import 'package:offlink/domain/identity/identity_manager.dart';
import 'package:offlink/domain/identity/identity_repository.dart';
import 'package:offlink/domain/identity/offlink_identity.dart';
import 'package:offlink/domain/identity/peer_address_book.dart';
import 'package:offlink/domain/messaging/direct_message_service.dart';
import 'package:offlink/domain/protocol/connection_payload.dart';
import 'package:offlink/domain/protocol/offlink_packet.dart';
import 'package:offlink/domain/protocol/packet_transport.dart';

import '../identity/fakes/fake_secure_key_storage.dart';

class MockIdentityRepository implements IdentityRepository {
  OfflinkIdentity? identity;

  @override
  Future<bool> hasIdentity() async => identity != null;

  @override
  Future<OfflinkIdentity?> loadIdentity() async => identity;

  @override
  Future<void> saveIdentity(OfflinkIdentity id) async {
    identity = id;
  }

  @override
  Future<void> clearIdentity() async {
    identity = null;
  }

  @override
  Future<void> updateUsername(String username) async {
    if (identity != null) {
      identity = identity!.copyWith(username: username);
    }
  }
}

class LoopbackTransport implements PacketTransport {
  final StreamController<OfflinkPacket> _incoming =
      StreamController<OfflinkPacket>.broadcast();
  final List<({String peerId, OfflinkPacket packet})> sent = [];

  LoopbackTransport? peerTransport;

  @override
  Stream<OfflinkPacket> get incomingPackets => _incoming.stream;

  @override
  List<String> get connectedPeerIds => ['peer-link'];

  @override
  Future<void> sendPacket({
    required String peerId,
    required OfflinkPacket packet,
  }) async {
    sent.add((peerId: peerId, packet: packet));
    peerTransport?._incoming.add(packet);
  }

  void dispose() {
    _incoming.close();
  }
}

void main() {
  group('Connection Request / Accept / Reject Flow', () {
    late IdentityKeyService aliceKeyService;
    late IdentityManager aliceIdentityManager;
    late PeerAddressBook aliceAddressBook;
    late LoopbackTransport aliceTransport;
    late SecureSessionService aliceSessionService;
    late DirectMessageService aliceService;

    late IdentityKeyService bobKeyService;
    late IdentityManager bobIdentityManager;
    late PeerAddressBook bobAddressBook;
    late LoopbackTransport bobTransport;
    late SecureSessionService bobSessionService;
    late DirectMessageService bobService;

    setUp(() async {
      // Alice setup
      aliceKeyService = IdentityKeyService(
        secureStorage: FakeSecureKeyStorage(),
      );
      aliceIdentityManager = IdentityManager(
        repository: MockIdentityRepository(),
        keyService: aliceKeyService,
        initializationService: IdentityInitializationService(
          nodeIdGenerator: NodeIdGenerator(),
          keyService: aliceKeyService,
        ),
      );
      await aliceIdentityManager.createIdentity(username: 'Alice');
      final aliceNodeId = aliceIdentityManager.currentIdentity!.nodeId;
      aliceAddressBook = PeerAddressBook(localNodeId: aliceNodeId);
      aliceTransport = LoopbackTransport();
      aliceSessionService = SecureSessionService(
        identityKeyService: aliceKeyService,
        getLocalNodeId: () => aliceNodeId,
        peerAddressBook: aliceAddressBook,
      );
      aliceService = DirectMessageService(
        packetTransport: aliceTransport,
        identityManager: aliceIdentityManager,
        secureSessionService: aliceSessionService,
        peerAddressBook: aliceAddressBook,
      );

      // Bob setup
      bobKeyService = IdentityKeyService(secureStorage: FakeSecureKeyStorage());
      bobIdentityManager = IdentityManager(
        repository: MockIdentityRepository(),
        keyService: bobKeyService,
        initializationService: IdentityInitializationService(
          nodeIdGenerator: NodeIdGenerator(),
          keyService: bobKeyService,
        ),
      );
      await bobIdentityManager.createIdentity(username: 'Bob');
      final bobNodeId = bobIdentityManager.currentIdentity!.nodeId;
      bobAddressBook = PeerAddressBook(localNodeId: bobNodeId);
      bobTransport = LoopbackTransport();
      bobSessionService = SecureSessionService(
        identityKeyService: bobKeyService,
        getLocalNodeId: () => bobNodeId,
        peerAddressBook: bobAddressBook,
      );
      bobService = DirectMessageService(
        packetTransport: bobTransport,
        identityManager: bobIdentityManager,
        secureSessionService: bobSessionService,
        peerAddressBook: bobAddressBook,
      );

      // Connect loopback transports
      aliceTransport.peerTransport = bobTransport;
      bobTransport.peerTransport = aliceTransport;
    });

    tearDown(() {
      aliceService.dispose();
      bobService.dispose();
      aliceTransport.dispose();
      bobTransport.dispose();
      aliceAddressBook.dispose();
      bobAddressBook.dispose();
    });

    test(
      'Alice sends connection request, Bob accepts, and secure session establishes',
      () async {
        final bobRequests = <ConnectionRequestPayload>[];
        final bobSub = bobService.incomingConnectionRequests.listen(
          bobRequests.add,
        );

        // Bob's auto-accept handler
        bobService.incomingConnectionRequests.listen((req) async {
          await bobService.respondToConnectionRequest(
            request: req,
            peerId: 'alice-ble-peerId',
            accept: true,
          );
        });

        final response = await aliceService.sendConnectionRequest(
          peerId: 'bob-ble-peerId',
          timeout: const Duration(seconds: 5),
        );

        expect(response.accepted, isTrue);
        expect(response.responderUsername, equals('Bob'));
        expect(
          response.responderNodeId,
          equals(bobIdentityManager.currentIdentity!.nodeId),
        );

        // Check that Alice recorded Bob in address book
        expect(
          aliceAddressBook.getNodeId('bob-ble-peerId'),
          equals(bobIdentityManager.currentIdentity!.nodeId),
        );
        expect(aliceAddressBook.getUsername('bob-ble-peerId'), equals('Bob'));

        // Check that Bob recorded Alice in address book
        expect(
          bobAddressBook.getNodeId('alice-ble-peerId'),
          equals(aliceIdentityManager.currentIdentity!.nodeId),
        );
        expect(bobAddressBook.getUsername('alice-ble-peerId'), equals('Alice'));

        await bobSub.cancel();
      },
    );

    test('Alice sends connection request, Bob declines with reason', () async {
      bobService.incomingConnectionRequests.listen((req) async {
        await bobService.respondToConnectionRequest(
          request: req,
          peerId: 'alice-ble-peerId',
          accept: false,
          reason: 'Busy right now',
        );
      });

      final response = await aliceService.sendConnectionRequest(
        peerId: 'bob-ble-peerId',
        timeout: const Duration(seconds: 5),
      );

      expect(response.accepted, isFalse);
      expect(response.reason, equals('Busy right now'));
    });

    test(
      'sendConnectionRequest times out if no response is received',
      () async {
        expect(
          () => aliceService.sendConnectionRequest(
            peerId: 'unresponsive-peer',
            timeout: const Duration(milliseconds: 100),
          ),
          throwsA(isA<TimeoutException>()),
        );
      },
    );
  });
}
