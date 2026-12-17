import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/bluetooth/ble_discovery_event.dart';
import 'package:offlink/bluetooth/ble_models.dart';
import 'package:offlink/bluetooth/ble_packet_channel.dart';
import 'package:offlink/bluetooth/ble_packet_transport.dart';
import 'package:offlink/bluetooth/ble_peripheral_packet_channel.dart';
import 'package:offlink/bluetooth/discovery.dart';
import 'package:offlink/bluetooth/flutter_blue_plus_device_connection.dart';
import 'package:offlink/bluetooth/phone_ble_connection.dart';
import 'package:offlink/domain/identity/peer_address_book.dart';
import 'package:offlink/domain/logging/app_log_service.dart';
import 'package:offlink/domain/messaging/chat_message.dart';
import 'package:offlink/domain/messaging/direct_message_service.dart';
import 'package:offlink/domain/messaging/message_repository.dart';
import 'package:offlink/domain/protocol/connection_payload.dart';
import 'package:offlink/domain/protocol/offlink_message_type.dart';
import 'package:offlink/domain/protocol/offlink_packet.dart';
import 'package:offlink/features/home_page.dart';
import 'package:offlink/features/logs/app_logs_page.dart';
import 'package:offlink/features/logs/chat_logs_page.dart';

class _FakeDiscovery implements BleDiscovery {
  final StreamController<BlePeer> _peers =
      StreamController<BlePeer>.broadcast();
  final StreamController<BleDiscoveryEvent> _events =
      StreamController<BleDiscoveryEvent>.broadcast();

  @override
  Stream<BlePeer> get discoveredPeers => _peers.stream;

  @override
  Stream<BleDiscoveryEvent> get discoveryEvents => _events.stream;

  @override
  Future<void> startAdvertising() async {}

  @override
  Future<void> stopAdvertising() async {}

  @override
  Future<void> startScanning() async {}

  @override
  Future<void> stopScanning() async {}

  @override
  Future<Set<String>> completeScanCycle() async => <String>{};

  Future<void> dispose() async {
    await _peers.close();
    await _events.close();
  }
}

class _FakeBleChannel implements BlePacketChannel {
  final StreamController<Uint8List> _incoming =
      StreamController<Uint8List>.broadcast();
  final StreamController<void> _disconnected =
      StreamController<void>.broadcast();
  bool _ready = false;

  @override
  Stream<Uint8List> get incomingPackets => _incoming.stream;

  @override
  Stream<void> get disconnected => _disconnected.stream;

  @override
  bool get isReady => _ready;

  @override
  int get maxPayloadBytes => 509;

  @override
  Future<void> initialize() async {
    _ready = true;
  }

  @override
  Future<void> sendBytes(Uint8List data) async {}

  @override
  Future<void> sendText(String value) async {}

  void emitIncoming(Uint8List bytes) => _incoming.add(bytes);

  @override
  Future<void> dispose() async {
    _ready = false;
    await _incoming.close();
    await _disconnected.close();
  }
}

class _FakePeripheralChannel implements BlePeripheralPacketChannel {
  final StreamController<Uint8List> _incoming =
      StreamController<Uint8List>.broadcast();
  final StreamController<bool> _subscriptions =
      StreamController<bool>.broadcast();

  @override
  Stream<Uint8List> get incomingData => _incoming.stream;

  @override
  Stream<bool> get subscriptionChanges => _subscriptions.stream;

  @override
  bool get isSubscribed => true;

  @override
  int get maxPayloadBytes => 509;

  @override
  Future<void> sendData(Uint8List data) async {}

  @override
  Future<void> dispose() async {
    await _incoming.close();
    await _subscriptions.close();
  }
}

class _EmptyMessageRepository extends MessageRepository {
  @override
  Future<void> saveMessage(
    ChatMessage message, {
    required String conversationId,
  }) async {}

  @override
  Future<List<ChatMessage>> getMessagesForConversation(
    String conversationId, {
    int limit = 100,
    int offset = 0,
  }) async => const [];

  @override
  Future<void> updateMessageStatus(
    String messageId,
    ChatMessageStatus status,
  ) async {}

  @override
  Stream<List<ChatMessage>> watchMessagesForConversation(
    String conversationId,
  ) => Stream.value(const []);

  @override
  Future<void> deleteMessagesForConversation(String conversationId) async {}
}

class _FakeDirectMessageService implements DirectMessageService {
  final StreamController<({String peerId, String username})> _identityUpdates =
      StreamController<({String peerId, String username})>.broadcast();
  final StreamController<ConnectionRequestPayload> _connectionRequests =
      StreamController<ConnectionRequestPayload>.broadcast();
  final StreamController<ChatMessage> _incomingMessages =
      StreamController<ChatMessage>.broadcast();

  bool? lastAcceptResponse;
  String? lastPeerIdResponse;

  @override
  PeerAddressBook? get peerAddressBook => null;

  @override
  Stream<({String peerId, String username})> get peerIdentityUpdates =>
      _identityUpdates.stream;

  @override
  Stream<ConnectionRequestPayload> get incomingConnectionRequests =>
      _connectionRequests.stream;

  @override
  Stream<ChatMessage> get incomingMessages => _incomingMessages.stream;

  @override
  Future<void> respondToConnectionRequest({
    required ConnectionRequestPayload request,
    required String peerId,
    required bool accept,
    String? reason,
  }) async {
    lastAcceptResponse = accept;
    lastPeerIdResponse = peerId;
  }

  void emitConnectionRequest(ConnectionRequestPayload request) {
    _connectionRequests.add(request);
  }

  @override
  Future<void> dispose() async {
    await _identityUpdates.close();
    await _connectionRequests.close();
    await _incomingMessages.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
    'incoming packet is received silently with no SnackBar, Dialog, or Last Received Packet card',
    (tester) async {
      final discovery = _FakeDiscovery();
      final channel = _FakeBleChannel();
      final devConn = FlutterBluePlusDeviceConnection(
        channelFactory: (BluetoothDevice d) => channel,
      );
      final bleConnection = PhoneBleConnection(deviceConnection: devConn);
      final peripheral = _FakePeripheralChannel();
      final transport = BlePacketTransport(
        deviceConnection: devConn,
        peripheralChannel: peripheral,
      );

      await tester.runAsync(() async {
        await transport.initializePeer('peer-1');
      });

      await tester.pumpWidget(
        MaterialApp(
          home: HomePage(
            bleConnection: bleConnection,
            packetTransport: transport,
            discovery: discovery,
          ),
        ),
      );
      await tester.pump();

      final incomingPacket = OfflinkPacket(
        messageId: 'msg-silent-1',
        senderNodeId: 'node-sender-1',
        recipientNodeId: 'node-local',
        messageType: OfflinkMessageType.text,
        timestamp: DateTime.now().toUtc(),
        ttl: 3,
        payload: 'Hello silently',
      );

      channel.emitIncoming(
        Uint8List.fromList(utf8.encode(incomingPacket.encode())),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.byType(SnackBar), findsNothing);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Last Received Packet'), findsNothing);
      expect(find.textContaining('Hello silently'), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await transport.dispose();
        await discovery.dispose();
        await bleConnection.dispose();
      });
    },
  );

  testWidgets(
    'connection request AlertDialog and accept/reject are preserved',
    (tester) async {
      final discovery = _FakeDiscovery();
      final devConn = FlutterBluePlusDeviceConnection(
        channelFactory: (BluetoothDevice d) => _FakeBleChannel(),
      );
      final bleConnection = PhoneBleConnection(deviceConnection: devConn);
      final transport = BlePacketTransport(
        deviceConnection: devConn,
        peripheralChannel: _FakePeripheralChannel(),
      );
      final directService = _FakeDirectMessageService();

      await tester.pumpWidget(
        MaterialApp(
          home: HomePage(
            bleConnection: bleConnection,
            packetTransport: transport,
            discovery: discovery,
            messageService: directService,
          ),
        ),
      );
      await tester.pump();

      directService.emitConnectionRequest(
        ConnectionRequestPayload(
          requestId: 'req-1',
          senderNodeId: 'node-alice',
          senderUsername: 'Alice',
          senderIdentityPublicKey: 'alice-pub-key',
          timestamp: DateTime.now().toUtc(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('Connection Request'), findsOneWidget);
      expect(find.text('Alice wants to connect with you.'), findsOneWidget);

      await tester.tap(find.text('Accept'));
      await tester.pumpAndSettle();

      expect(directService.lastAcceptResponse, isTrue);
      expect(find.byType(AlertDialog), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await directService.dispose();
        await transport.dispose();
        await discovery.dispose();
        await bleConnection.dispose();
      });
    },
  );

  testWidgets('HomePage drawer navigates to Chat Logs and App Logs screens', (
    tester,
  ) async {
    final discovery = _FakeDiscovery();
    final devConn = FlutterBluePlusDeviceConnection(
      channelFactory: (BluetoothDevice d) => _FakeBleChannel(),
    );
    final bleConnection = PhoneBleConnection(deviceConnection: devConn);
    final peripheral = _FakePeripheralChannel();
    final transport = BlePacketTransport(
      deviceConnection: devConn,
      peripheralChannel: peripheral,
    );
    final appLogService = AppLogService();
    final messageRepo = _EmptyMessageRepository();

    await tester.pumpWidget(
      MaterialApp(
        home: HomePage(
          bleConnection: bleConnection,
          packetTransport: transport,
          discovery: discovery,
          messageRepository: messageRepo,
          appLogService: appLogService,
        ),
      ),
    );
    await tester.pump();

    // Open drawer and navigate to Chat Logs.
    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    expect(find.text('Chat Logs'), findsOneWidget);
    expect(find.text('App Logs'), findsOneWidget);

    await tester.tap(find.text('Chat Logs'));
    await tester.pumpAndSettle();
    expect(find.byType(ChatLogsPage), findsOneWidget);

    // Return to HomePage, open drawer, navigate to App Logs.
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('App Logs'));
    await tester.pumpAndSettle();
    expect(find.byType(AppLogsPage), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await appLogService.dispose();
      await transport.dispose();
      await discovery.dispose();
      await bleConnection.dispose();
    });
  });
}
