import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/bluetooth/ble_models.dart';
import 'package:offlink/bluetooth/ble_packet_channel.dart';
import 'package:offlink/bluetooth/ble_packet_transport.dart';
import 'package:offlink/bluetooth/ble_peripheral_packet_channel.dart';
import 'package:offlink/bluetooth/connection.dart';
import 'package:offlink/bluetooth/flutter_blue_plus_device_connection.dart';
import 'package:offlink/core/identity/node_id_generator.dart';
import 'package:offlink/crypto/identity/identity_key_service.dart';
import 'package:offlink/domain/identity/identity_initialization_service.dart';
import 'package:offlink/domain/identity/identity_manager.dart';
import 'package:offlink/domain/identity/identity_repository.dart';
import 'package:offlink/domain/identity/offlink_identity.dart';
import 'package:offlink/domain/lifecycle/connection_recovery_coordinator.dart';
import 'package:offlink/domain/lifecycle/pending_message_recovery_service.dart';
import 'package:offlink/domain/messaging/chat_message.dart';
import 'package:offlink/domain/messaging/direct_message_service.dart';
import 'package:offlink/domain/messaging/message_repository.dart';
import 'package:offlink/domain/protocol/offlink_message_type.dart';
import 'package:offlink/domain/protocol/offlink_packet.dart';

import '../identity/fakes/fake_secure_key_storage.dart';

class _TrackingBlePacketChannel implements BlePacketChannel {
  final StreamController<Uint8List> _incomingController =
      StreamController<Uint8List>.broadcast();
  final StreamController<void> _disconnectedController =
      StreamController<void>.broadcast();

  final List<Uint8List> sentBytesList = <Uint8List>[];
  int initializeCount = 0;
  bool _ready = false;
  bool isDisposed = false;
  bool failOnInitialize = false;

  @override
  Stream<Uint8List> get incomingPackets => _incomingController.stream;

  @override
  Stream<void> get disconnected => _disconnectedController.stream;

  @override
  bool get isReady => _ready && !isDisposed;

  @override
  int get maxPayloadBytes => 509;

  @override
  Future<void> initialize() async {
    initializeCount++;
    if (failOnInitialize) {
      throw StateError('Simulated service discovery / CCCD failure');
    }
    _ready = true;
  }

  @override
  Future<void> sendBytes(Uint8List data) async {
    if (!isReady) {
      throw StateError('Channel not ready');
    }
    sentBytesList.add(data);
  }

  @override
  Future<void> sendText(String value) async {
    await sendBytes(Uint8List.fromList(utf8.encode(value)));
  }

  void emitIncoming(Uint8List bytes) {
    if (!_incomingController.isClosed) {
      _incomingController.add(bytes);
    }
  }

  void simulateDisconnect() {
    _ready = false;
    if (!_disconnectedController.isClosed) {
      _disconnectedController.add(null);
    }
  }

  @override
  Future<void> dispose() async {
    isDisposed = true;
    _ready = false;
    if (!_incomingController.isClosed) {
      await _incomingController.close();
    }
    if (!_disconnectedController.isClosed) {
      await _disconnectedController.close();
    }
  }
}

class _TrackingPeripheralChannel implements BlePeripheralPacketChannel {
  final StreamController<Uint8List> _incomingController =
      StreamController<Uint8List>.broadcast();
  final StreamController<bool> _subscriptionController =
      StreamController<bool>.broadcast();

  final List<Uint8List> sentDataList = <Uint8List>[];
  int sendDataCallCount = 0;
  bool _subscribed = false;
  bool isDisposed = false;

  @override
  Stream<Uint8List> get incomingData => _incomingController.stream;

  @override
  bool get isSubscribed => _subscribed && !isDisposed;

  @override
  int get maxPayloadBytes => 509;

  @override
  Stream<bool> get subscriptionChanges => _subscriptionController.stream;

  void setSubscribed(bool subscribed) {
    if (_subscribed == subscribed) return;
    _subscribed = subscribed;
    if (!_subscriptionController.isClosed) {
      _subscriptionController.add(subscribed);
    }
  }

  void emitIncoming(Uint8List data) {
    if (!_incomingController.isClosed) {
      _incomingController.add(data);
    }
  }

  @override
  Future<void> sendData(Uint8List data) async {
    sendDataCallCount++;
    if (!isSubscribed) {
      throw const BlePeripheralNotSubscribedException();
    }
    sentDataList.add(data);
  }

  @override
  Future<void> dispose() async {
    isDisposed = true;
    _subscribed = false;
    if (!_incomingController.isClosed) {
      await _incomingController.close();
    }
    if (!_subscriptionController.isClosed) {
      await _subscriptionController.close();
    }
  }
}

class _FakeBleConnection implements BleConnection {
  final StreamController<BleConnectionState> _states =
      StreamController<BleConnectionState>.broadcast();
  int connectCalls = 0;

  @override
  Stream<BleConnectionState> get connectionStates => _states.stream;

  @override
  Future<void> connect(BlePeer peer) async {
    connectCalls++;
    _states.add(BleConnectionState.connected);
  }

  @override
  Future<void> disconnect(String peerId) async {
    _states.add(BleConnectionState.disconnected);
  }
}

class _InMemoryIdentityRepository implements IdentityRepository {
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
  final Map<String, ChatMessage> _messages = <String, ChatMessage>{};

  @override
  Future<void> saveMessage(
    ChatMessage message, {
    required String conversationId,
  }) async {
    _messages[message.id] = message;
  }

  @override
  Future<void> updateMessageStatus(
    String messageId,
    ChatMessageStatus status,
  ) async {
    final existing = _messages[messageId];
    if (existing != null) {
      _messages[messageId] = existing.copyWith(status: status);
    }
  }

  @override
  Future<List<ChatMessage>> getMessagesForConversation(
    String conversationId, {
    int limit = 50,
    int offset = 0,
  }) async {
    return _messages.values
        .where((m) => m.conversationId == conversationId)
        .toList();
  }

  @override
  Stream<List<ChatMessage>> watchMessagesForConversation(
    String conversationId,
  ) => Stream.value(
    _messages.values.where((m) => m.conversationId == conversationId).toList(),
  );

  @override
  Future<void> deleteMessagesForConversation(String conversationId) async {
    _messages.removeWhere((_, m) => m.conversationId == conversationId);
  }

  @override
  Future<ChatMessage?> getMessageById(String messageId) async {
    return _messages[messageId];
  }

  @override
  Future<List<ChatMessage>> getPendingMessages({int limit = 100}) async {
    return _messages.values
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
  }) async => _messages.values.skip(offset).take(limit).toList();

  @override
  Stream<List<ChatMessage>> watchAllMessages({int limit = 200}) =>
      Stream.value(_messages.values.take(limit).toList());
}

OfflinkPacket _packet({
  required String id,
  String sender = 'node-a',
  String recipient = 'node-b',
  String payload = 'hello',
}) {
  return OfflinkPacket(
    version: 1,
    messageId: id,
    senderNodeId: sender,
    recipientNodeId: recipient,
    messageType: OfflinkMessageType.text,
    timestamp: DateTime.utc(2026, 12, 9, 7, 0),
    ttl: 3,
    payload: payload,
  );
}

void main() {
  group('P0 BLE Lifecycle Regression Tests', () {
    test(
      '1 & 2. Central disconnect triggers cleanup and disposes stale subscriptions',
      () async {
        final createdChannels = <_TrackingBlePacketChannel>[];
        final disconnectedPeers = <String>[];

        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (BluetoothDevice _) {
              final ch = _TrackingBlePacketChannel();
              createdChannels.add(ch);
              return ch;
            },
          ),
          onPeerDisconnected: disconnectedPeers.add,
        );

        await transport.initializePeer('AA:BB:CC:DD:EE:01');
        expect(transport.hasChannel('AA:BB:CC:DD:EE:01'), isTrue);
        expect(transport.connectedPeerIds, contains('AA:BB:CC:DD:EE:01'));

        final firstChannel = createdChannels.single;
        firstChannel.simulateDisconnect();
        await Future<void>.delayed(Duration.zero);

        expect(disconnectedPeers, equals(['AA:BB:CC:DD:EE:01']));
        expect(transport.hasChannel('AA:BB:CC:DD:EE:01'), isFalse);
        expect(transport.connectedPeerIds, isEmpty);
        expect(firstChannel.isDisposed, isTrue);

        await transport.dispose();
      },
    );

    test(
      '3 & 4. Reconnection creates fresh channel and requires notification readiness before succeeding',
      () async {
        final createdChannels = <_TrackingBlePacketChannel>[];
        final bleConnection = _FakeBleConnection();

        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (BluetoothDevice _) {
              final ch = _TrackingBlePacketChannel();
              createdChannels.add(ch);
              return ch;
            },
          ),
        );

        final recovery = ConnectionRecoveryCoordinator(
          connection: bleConnection,
          initialDelay: const Duration(milliseconds: 10),
          minAttemptSpacing: Duration.zero,
          random: Random(1),
          onPrepareChannel: (peerId) => transport.initializePeer(peerId),
        );

        final events = <RecoveryEvent>[];
        final sub = recovery.recoveryEvents.listen(events.add);

        const peer = BlePeer(
          peerId: 'AA:BB:CC:DD:EE:02',
          displayName: 'Peer B',
        );
        recovery.trackPeer(peer);
        await transport.initializePeer(peer.peerId);
        expect(createdChannels, hasLength(1));

        // Simulate disconnect and trigger recovery
        createdChannels.first.simulateDisconnect();
        await Future<void>.delayed(Duration.zero);
        recovery.onPeerDisconnected(peer.peerId);

        // Wait for reconnect + onPrepareChannel
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(bleConnection.connectCalls, equals(1));
        expect(createdChannels, hasLength(2));
        expect(createdChannels[1].initializeCount, equals(1));
        expect(createdChannels[1].isReady, isTrue);
        expect(transport.hasChannel(peer.peerId), isTrue);
        expect(
          events.map((e) => e.type),
          contains(RecoveryEventType.succeeded),
        );

        await sub.cancel();
        recovery.dispose();
        await transport.dispose();
      },
    );

    test(
      '4b. Reconnection fails closed if notification setup throws during onPrepareChannel',
      () async {
        final bleConnection = _FakeBleConnection();
        final recovery = ConnectionRecoveryCoordinator(
          connection: bleConnection,
          maxAttempts: 1,
          initialDelay: const Duration(milliseconds: 10),
          minAttemptSpacing: Duration.zero,
          random: Random(1),
          onPrepareChannel: (_) async {
            throw StateError('CCCD write failed');
          },
        );

        final events = <RecoveryEvent>[];
        final sub = recovery.recoveryEvents.listen(events.add);

        const peer = BlePeer(
          peerId: 'AA:BB:CC:DD:EE:03',
          displayName: 'Peer C',
        );
        recovery.trackPeer(peer);
        recovery.onPeerDisconnected(peer.peerId);

        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(
          events.any((e) => e.type == RecoveryEventType.failedAttempt),
          isTrue,
        );
        expect(
          events.any((e) => e.type == RecoveryEventType.succeeded),
          isFalse,
        );

        await sub.cancel();
        recovery.dispose();
      },
    );

    test(
      '5. Duplicate reconnect calls do not create duplicate listeners',
      () async {
        final createdChannels = <_TrackingBlePacketChannel>[];
        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (BluetoothDevice _) {
              final ch = _TrackingBlePacketChannel();
              createdChannels.add(ch);
              return ch;
            },
          ),
        );

        final received = <OfflinkPacket>[];
        final sub = transport.incomingPackets.listen(received.add);

        // Concurrent initializePeer calls should share a single initialization.
        await Future.wait([
          transport.initializePeer('AA:BB:CC:DD:EE:04'),
          transport.initializePeer('AA:BB:CC:DD:EE:04'),
        ]);
        expect(createdChannels, hasLength(1));

        // Re-initialize sequentially (e.g. reconnect) should dispose old channel.
        await transport.initializePeer('AA:BB:CC:DD:EE:04');
        expect(createdChannels, hasLength(2));
        expect(createdChannels[0].isDisposed, isTrue);

        final pkt = _packet(id: 'msg-dup-check', payload: 'once');
        createdChannels[1].emitIncoming(
          Uint8List.fromList(utf8.encode(pkt.encode())),
        );
        await Future<void>.delayed(Duration.zero);

        expect(received, hasLength(1));
        expect(received.single.payload, equals('once'));

        await sub.cancel();
        await transport.dispose();
      },
    );

    test(
      '6 & 7. Peripheral subscription activation and unsubscribe update subscriber state',
      () async {
        final peripheral = _TrackingPeripheralChannel();
        final readyPeers = <String>[];

        final transport = BlePacketTransport(
          deviceConnection: const FlutterBluePlusDeviceConnection(),
          peripheralChannel: peripheral,
          onPeerReady: readyPeers.add,
        );

        // Central subscribes and sends initial packet
        peripheral.setSubscribed(true);
        final incoming = _packet(id: 'msg-in-1', sender: 'node-central');
        peripheral.emitIncoming(
          Uint8List.fromList(utf8.encode(incoming.encode())),
        );
        await Future<void>.delayed(Duration.zero);

        expect(transport.hasChannel('node-central'), isTrue);
        expect(transport.connectedPeerIds, contains('node-central'));

        // Central unsubscribes / disconnects
        peripheral.setSubscribed(false);
        await Future<void>.delayed(Duration.zero);

        expect(transport.hasChannel('node-central'), isFalse);
        expect(transport.connectedPeerIds, isEmpty);

        // Central re-subscribes
        peripheral.setSubscribed(true);
        await Future<void>.delayed(Duration.zero);

        expect(transport.hasChannel('node-central'), isTrue);
        expect(readyPeers, contains('node-central'));

        await transport.dispose();
      },
    );

    test(
      '8. Sending with zero subscribers does not call plugin sendData',
      () async {
        final peripheral = _TrackingPeripheralChannel();
        peripheral.setSubscribed(false);

        final transport = BlePacketTransport(
          deviceConnection: const FlutterBluePlusDeviceConnection(),
          peripheralChannel: peripheral,
        );

        await expectLater(
          () => transport.sendPacket(
            peerId: 'node-central',
            packet: _packet(id: 'msg-no-sub', payload: 'blocked'),
          ),
          throwsA(isA<BlePeripheralNotSubscribedException>()),
        );

        expect(peripheral.sendDataCallCount, equals(0));
        expect(peripheral.sentDataList, isEmpty);

        await transport.dispose();
      },
    );

    test(
      '9. Subscription loss during messaging preserves pending messages and delivers after resubscribe',
      () async {
        final peripheral = _TrackingPeripheralChannel();
        peripheral.setSubscribed(true);

        final transport = BlePacketTransport(
          deviceConnection: const FlutterBluePlusDeviceConnection(),
          peripheralChannel: peripheral,
        );

        final keyService = IdentityKeyService(
          secureStorage: FakeSecureKeyStorage(),
        );
        final identityManager = IdentityManager(
          repository: _InMemoryIdentityRepository(),
          keyService: keyService,
          initializationService: IdentityInitializationService(
            nodeIdGenerator: NodeIdGenerator(),
            keyService: keyService,
          ),
        );
        await identityManager.createIdentity(username: 'Bob');

        final messageRepo = _InMemoryMessageRepository();
        final messageService = DirectMessageService(
          packetTransport: transport,
          identityManager: identityManager,
          messageRepository: messageRepo,
        );

        final recovery = PendingMessageRecoveryService(
          messageService: messageService,
          messageRepository: messageRepo,
          ackTimeout: Duration.zero,
        );
        transport.onPeerReady = (peerId) =>
            recovery.onPeerOrRouteAvailable(peerId);

        // Register central as a known peripheral peer, then drop subscription.
        transport.registerConnectedPeer('node-alice');
        peripheral.setSubscribed(false);
        await Future<void>.delayed(Duration.zero);

        final sentMsg = await messageService.sendMessage(
          peerId: 'node-alice',
          recipientNodeId: 'node-alice',
          content: 'offline-safe',
        );

        expect(sentMsg.status, equals(ChatMessageStatus.sent));
        expect(peripheral.sendDataCallCount, equals(0));
        final pending = await messageRepo.getPendingMessages();
        expect(pending.map((m) => m.id), contains(sentMsg.id));

        // Central re-subscribes -> pending message is retried and sent.
        peripheral.setSubscribed(true);
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(peripheral.sendDataCallCount, equals(1));
        expect(peripheral.sentDataList, hasLength(1));

        recovery.dispose();
        messageService.dispose();
        await transport.dispose();
      },
    );

    test(
      '10. Old callbacks from stale channel cannot corrupt newer connection state',
      () async {
        final createdChannels = <_TrackingBlePacketChannel>[];
        final disconnectedPeers = <String>[];
        final received = <OfflinkPacket>[];

        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (BluetoothDevice _) {
              final ch = _TrackingBlePacketChannel();
              createdChannels.add(ch);
              return ch;
            },
          ),
          onPeerDisconnected: disconnectedPeers.add,
        );
        final sub = transport.incomingPackets.listen(received.add);

        await transport.initializePeer('AA:BB:CC:DD:EE:05');
        final oldChannel = createdChannels[0];

        // Replace with a fresh channel
        await transport.initializePeer('AA:BB:CC:DD:EE:05');
        final newChannel = createdChannels[1];

        // Late disconnect & packet from oldChannel must be ignored
        oldChannel.simulateDisconnect();
        oldChannel.emitIncoming(
          Uint8List.fromList(
            utf8.encode(_packet(id: 'stale', payload: 'stale').encode()),
          ),
        );
        await Future<void>.delayed(Duration.zero);

        expect(disconnectedPeers, isEmpty);
        expect(transport.hasChannel('AA:BB:CC:DD:EE:05'), isTrue);
        expect(newChannel.isDisposed, isFalse);
        expect(received, isEmpty);

        await sub.cancel();
        await transport.dispose();
      },
    );

    test(
      '11. Both communication directions remain independently functional',
      () async {
        final centralChannel = _TrackingBlePacketChannel();
        final peripheralChannel = _TrackingPeripheralChannel();
        peripheralChannel.setSubscribed(true);

        final transport = BlePacketTransport(
          deviceConnection: FlutterBluePlusDeviceConnection(
            channelFactory: (BluetoothDevice _) => centralChannel,
          ),
          peripheralChannel: peripheralChannel,
        );

        await transport.initializePeer('AA:BB:CC:DD:EE:06');
        transport.registerConnectedPeer('node-remote-central');

        // Central -> Remote Peripheral via centralChannel
        await transport.sendPacket(
          peerId: 'AA:BB:CC:DD:EE:06',
          packet: _packet(id: 'c2p-1', payload: 'hello peripheral'),
        );
        expect(centralChannel.sentBytesList, hasLength(1));
        expect(peripheralChannel.sentDataList, isEmpty);

        // Local Peripheral -> Remote Central via peripheralChannel
        await transport.sendPacket(
          peerId: 'node-remote-central',
          packet: _packet(id: 'p2c-1', payload: 'hello central'),
        );
        expect(peripheralChannel.sentDataList, hasLength(1));
        expect(centralChannel.sentBytesList, hasLength(1));

        // Losing peripheral subscriber does not affect centralChannel
        peripheralChannel.setSubscribed(false);
        await Future<void>.delayed(Duration.zero);
        expect(transport.hasChannel('AA:BB:CC:DD:EE:06'), isTrue);
        expect(transport.hasChannel('node-remote-central'), isFalse);

        await transport.sendPacket(
          peerId: 'AA:BB:CC:DD:EE:06',
          packet: _packet(id: 'c2p-2', payload: 'still works'),
        );
        expect(centralChannel.sentBytesList, hasLength(2));

        await transport.dispose();
      },
    );
  });
}
