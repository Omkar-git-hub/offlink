import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/bluetooth/ble_packet_channel.dart';
import 'package:offlink/bluetooth/ble_packet_transport.dart';
import 'package:offlink/bluetooth/ble_peripheral_packet_channel.dart';
import 'package:offlink/bluetooth/flutter_blue_plus_device_connection.dart';
import 'package:offlink/core/identity/node_id_generator.dart';
import 'package:offlink/crypto/identity/identity_key_service.dart';
import 'package:offlink/domain/identity/identity_initialization_service.dart';
import 'package:offlink/domain/identity/identity_manager.dart';
import 'package:offlink/domain/identity/identity_repository.dart';
import 'package:offlink/domain/identity/offlink_identity.dart';
import 'package:offlink/domain/identity/peer_address_book.dart';
import 'package:offlink/domain/lifecycle/pending_message_recovery_service.dart';
import 'package:offlink/domain/mesh/mesh_packet_router.dart';
import 'package:offlink/domain/messaging/chat_message.dart';
import 'package:offlink/domain/messaging/direct_message_service.dart';
import 'package:offlink/domain/messaging/message_repository.dart';
import 'package:offlink/domain/protocol/offlink_message_type.dart';
import 'package:offlink/domain/protocol/offlink_packet.dart';

import '../identity/fakes/fake_secure_key_storage.dart';

class _StubIdentityRepository implements IdentityRepository {
  OfflinkIdentity? _identity;

  @override
  Future<bool> hasIdentity() async => _identity != null;

  @override
  Future<OfflinkIdentity?> loadIdentity() async => _identity;

  @override
  Future<void> saveIdentity(OfflinkIdentity identity) async {
    _identity = identity;
  }

  @override
  Future<void> clearIdentity() async {
    _identity = null;
  }

  @override
  Future<void> updateUsername(String username) async {
    _identity = _identity?.copyWith(username: username);
  }
}

class _InMemoryMessageRepository implements MessageRepository {
  final Map<String, ChatMessage> messages = <String, ChatMessage>{};

  @override
  Future<void> saveMessage(
    ChatMessage message, {
    required String conversationId,
  }) async {
    messages[message.id] = message;
  }

  @override
  Future<void> updateMessageStatus(
    String messageId,
    ChatMessageStatus status,
  ) async {
    final existing = messages[messageId];
    if (existing != null) {
      messages[messageId] = existing.copyWith(status: status);
    }
  }

  @override
  Future<List<ChatMessage>> getMessagesForConversation(
    String conversationId, {
    int limit = 100,
    int offset = 0,
  }) async {
    return messages.values
        .where((m) => m.conversationId == conversationId)
        .toList();
  }

  @override
  Stream<List<ChatMessage>> watchMessagesForConversation(
    String conversationId,
  ) => Stream.value(
    messages.values.where((m) => m.conversationId == conversationId).toList(),
  );

  @override
  Future<void> deleteMessagesForConversation(String conversationId) async {
    messages.removeWhere((_, m) => m.conversationId == conversationId);
  }

  @override
  Future<ChatMessage?> getMessageById(String messageId) async {
    return messages[messageId];
  }

  @override
  Future<List<ChatMessage>> getPendingMessages({int limit = 50}) async {
    return messages.values
        .where(
          (m) =>
              m.isOutgoing &&
              (m.status == ChatMessageStatus.sending ||
                  m.status == ChatMessageStatus.sent),
        )
        .take(limit)
        .toList();
  }

  @override
  Future<int> pruneExpiredMessages({
    Duration maxAge = const Duration(hours: 24),
  }) async => 0;

  @override
  Future<List<ChatMessage>> getAllMessages({
    int limit = 200,
    int offset = 0,
  }) async => messages.values.skip(offset).take(limit).toList();

  @override
  Stream<List<ChatMessage>> watchAllMessages({int limit = 200}) =>
      Stream.value(messages.values.take(limit).toList());
}

class _FakeCentralChannel implements BlePacketChannel {
  final StreamController<Uint8List> _incoming =
      StreamController<Uint8List>.broadcast();
  final StreamController<void> _disconnected =
      StreamController<void>.broadcast();

  final List<OfflinkPacket> sentPackets = <OfflinkPacket>[];
  bool _ready = false;
  bool _disposed = false;

  @override
  Stream<Uint8List> get incomingPackets => _incoming.stream;

  @override
  Stream<void> get disconnected => _disconnected.stream;

  @override
  bool get isReady => _ready && !_disposed;

  @override
  int get maxPayloadBytes => 509;

  @override
  Future<void> initialize() async {
    _ready = true;
  }

  @override
  Future<void> sendBytes(Uint8List data) async {
    if (!isReady) {
      throw StateError('Channel disconnected');
    }
    sentPackets.add(OfflinkPacket.decode(utf8.decode(data)));
  }

  @override
  Future<void> sendText(String value) async {
    await sendBytes(Uint8List.fromList(utf8.encode(value)));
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

class _FakePeripheralChannel implements BlePeripheralPacketChannel {
  final StreamController<Uint8List> _incoming =
      StreamController<Uint8List>.broadcast();
  final StreamController<bool> _subs = StreamController<bool>.broadcast();

  @override
  Stream<Uint8List> get incomingData => _incoming.stream;

  @override
  bool get isSubscribed => false;

  @override
  int get maxPayloadBytes => 509;

  @override
  Stream<bool> get subscriptionChanges => _subs.stream;

  @override
  Future<void> sendData(Uint8List data) async {
    throw const BlePeripheralNotSubscribedException();
  }

  @override
  Future<void> dispose() async {
    await _incoming.close();
    await _subs.close();
  }
}

Future<IdentityManager> _createIdentityManager(String username) async {
  final keyService = IdentityKeyService(secureStorage: FakeSecureKeyStorage());
  final manager = IdentityManager(
    repository: _StubIdentityRepository(),
    keyService: keyService,
    initializationService: IdentityInitializationService(
      nodeIdGenerator: NodeIdGenerator(),
      keyService: keyService,
    ),
  );
  await manager.createIdentity(username: username);
  return manager;
}

void main() {
  group('Issue 1 — BLE peerId to cryptographic nodeId recovery', () {
    test(
      'resolves BLE peerId to nodeId and retries only the matching recipient',
      () async {
        final channels = <String, _FakeCentralChannel>{};
        final addressBook = PeerAddressBook(localNodeId: 'node-alice');
        addressBook.registerPeer(
          peerId: 'AA:BB:CC:DD:EE:01',
          nodeId: 'node-bob',
        );
        addressBook.registerPeer(
          peerId: 'AA:BB:CC:DD:EE:02',
          nodeId: 'node-charlie',
        );

        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (BluetoothDevice d) {
              final ch = _FakeCentralChannel();
              channels[d.remoteId.str] = ch;
              return ch;
            },
          ),
          peripheralChannel: _FakePeripheralChannel(),
        );

        final router = MeshPacketRouter(
          transport: transport,
          getLocalNodeId: () => 'node-alice',
          peerAddressBook: addressBook,
        );

        final identityManager = await _createIdentityManager('Alice');
        final repo = _InMemoryMessageRepository();
        final messageService = DirectMessageService(
          packetTransport: router,
          identityManager: identityManager,
          messageRepository: repo,
          peerAddressBook: addressBook,
        );

        final recovery = PendingMessageRecoveryService(
          messageService: messageService,
          messageRepository: repo,
          peerAddressBook: addressBook,
          ackTimeout: Duration.zero,
        );

        // Save pending messages for Bob and Charlie while offline
        await messageService.sendMessage(
          peerId: 'AA:BB:CC:DD:EE:01',
          recipientNodeId: 'node-bob',
          content: 'for-bob',
        );
        await messageService.sendMessage(
          peerId: 'AA:BB:CC:DD:EE:02',
          recipientNodeId: 'node-charlie',
          content: 'for-charlie',
        );

        // Connect Bob's BLE MAC only
        transport.onPeerReady = (peerId) {
          router.addDirectNeighbor(peerId);
          final resolved = addressBook.getNodeId(peerId);
          if (resolved != null) {
            router.addDirectNeighbor(resolved);
            recovery.onPeerOrRouteAvailable(resolved);
          }
        };

        await transport.initializePeer('AA:BB:CC:DD:EE:01');
        await Future<void>.delayed(const Duration(milliseconds: 20));

        final bobChannel = channels['AA:BB:CC:DD:EE:01']!;
        expect(bobChannel.sentPackets, hasLength(1));
        expect(
          bobChannel.sentPackets.single.recipientNodeId,
          equals('node-bob'),
        );
        expect(bobChannel.sentPackets.single.payload, equals('for-bob'));
        expect(channels['AA:BB:CC:DD:EE:02'], isNull);

        recovery.dispose();
        messageService.dispose();
        router.dispose();
        await transport.dispose();
      },
    );

    test(
      'missing peer mapping returns 0 and does not flush unrelated recipients',
      () async {
        final addressBook = PeerAddressBook(localNodeId: 'node-alice');
        final transport = BlePacketTransport(
          deviceConnection: const FlutterBluePlusDeviceConnection(),
          peripheralChannel: _FakePeripheralChannel(),
        );
        final identityManager = await _createIdentityManager('Alice');
        final repo = _InMemoryMessageRepository();
        final messageService = DirectMessageService(
          packetTransport: transport,
          identityManager: identityManager,
          messageRepository: repo,
          peerAddressBook: addressBook,
        );

        final recovery = PendingMessageRecoveryService(
          messageService: messageService,
          messageRepository: repo,
          peerAddressBook: addressBook,
          ackTimeout: Duration.zero,
        );

        await messageService.sendMessage(
          peerId: 'node-bob',
          recipientNodeId: 'node-bob',
          content: 'bob-only',
        );

        final retried = await recovery.onPeerOrRouteAvailable(
          'AA:BB:CC:DD:EE:99',
        );
        expect(retried, equals(0));
        expect(recovery.getRetryCount(repo.messages.keys.single), equals(0));

        recovery.dispose();
        messageService.dispose();
        await transport.dispose();
      },
    );
  });

  group('Issue 2 — Pending retry wake-up on transport failure', () {
    test(
      'failed send wakes suspended timer, retries once on recovery, avoids duplicates, and awaits ACK',
      () async {
        final channels = <String, _FakeCentralChannel>{};
        final addressBook = PeerAddressBook(localNodeId: 'node-alice');
        addressBook.registerPeer(
          peerId: 'AA:BB:CC:DD:EE:03',
          nodeId: 'node-bob',
        );

        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (BluetoothDevice d) {
              final ch = _FakeCentralChannel();
              channels[d.remoteId.str] = ch;
              return ch;
            },
          ),
          peripheralChannel: _FakePeripheralChannel(),
        );

        final router = MeshPacketRouter(
          transport: transport,
          getLocalNodeId: () => 'node-alice',
          peerAddressBook: addressBook,
        );

        final identityManager = await _createIdentityManager('Alice');
        final repo = _InMemoryMessageRepository();
        final messageService = DirectMessageService(
          packetTransport: router,
          identityManager: identityManager,
          messageRepository: repo,
          peerAddressBook: addressBook,
        );

        final recovery = PendingMessageRecoveryService(
          messageService: messageService,
          messageRepository: repo,
          peerAddressBook: addressBook,
          ackTimeout: Duration.zero,
          checkInterval: const Duration(milliseconds: 50),
          initialBackoff: const Duration(milliseconds: 50),
        );
        messageService.onPendingMessageQueued =
            recovery.notifyPendingMessageQueued;

        // Start with empty queue -> periodic timer suspends
        recovery.start();
        await Future<void>.delayed(Duration.zero);
        expect(recovery.isPeriodicTimerRunning, isFalse);

        // Connect and then immediately disconnect to simulate transport failure
        await transport.initializePeer('AA:BB:CC:DD:EE:03');
        channels['AA:BB:CC:DD:EE:03']!.simulateDisconnect();
        await Future<void>.delayed(Duration.zero);

        final msg = await messageService.sendMessage(
          peerId: 'AA:BB:CC:DD:EE:03',
          recipientNodeId: 'node-bob',
          content: 'wake-up-test',
        );

        // Persisted as sent (not delivered), single queue entry, timer woken up
        expect(msg.status, equals(ChatMessageStatus.sent));
        expect(repo.messages, hasLength(1));
        expect(recovery.isPeriodicTimerRunning, isTrue);

        // Reconnect peer -> periodic retry delivers packet once
        await transport.initializePeer('AA:BB:CC:DD:EE:03');
        await Future<void>.delayed(const Duration(milliseconds: 90));

        final activeChannel = channels['AA:BB:CC:DD:EE:03']!;
        expect(activeChannel.sentPackets, hasLength(1));
        // Still not delivered until application-level ACK arrives
        expect(
          (await repo.getMessageById(msg.id))!.status,
          equals(ChatMessageStatus.sent),
        );

        // Simulate application-level ACK arriving from Bob
        await router.onPacketReceived(
          OfflinkPacket(
            messageId: 'ack-1',
            senderNodeId: 'node-bob',
            recipientNodeId: 'node-alice',
            messageType: OfflinkMessageType.acknowledgement,
            timestamp: DateTime.now().toUtc(),
            ttl: 3,
            payload: msg.id,
          ),
          fromPeerId: 'AA:BB:CC:DD:EE:03',
        );
        await Future<void>.delayed(Duration.zero);

        expect(
          (await repo.getMessageById(msg.id))!.status,
          equals(ChatMessageStatus.delivered),
        );
        expect(await repo.getPendingMessages(), isEmpty);

        // Subsequent scan suspends timer and does not duplicate sends
        final retriedAfterAck = await recovery.processPendingMessages();
        expect(retriedAfterAck, equals(0));
        expect(activeChannel.sentPackets, hasLength(1));

        recovery.dispose();
        messageService.dispose();
        router.dispose();
        await transport.dispose();
      },
    );
  });
}
