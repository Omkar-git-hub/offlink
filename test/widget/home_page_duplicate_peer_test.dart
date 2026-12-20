import 'dart:async';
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
import 'package:offlink/domain/lifecycle/connection_recovery_coordinator.dart';
import 'package:offlink/domain/messaging/chat_message.dart';
import 'package:offlink/domain/messaging/direct_message_service.dart';
import 'package:offlink/domain/protocol/connection_payload.dart';
import 'package:offlink/features/home_page.dart';

class _FakeDiscovery implements BleDiscovery {
  final StreamController<BlePeer> _peers =
      StreamController<BlePeer>.broadcast();
  final StreamController<BleDiscoveryEvent> _events =
      StreamController<BleDiscoveryEvent>.broadcast();

  @override
  Stream<BlePeer> get discoveredPeers => _peers.stream;

  @override
  Stream<BleDiscoveryEvent> get discoveryEvents => _events.stream;

  void emitDiscovered(BlePeer peer) {
    _peers.add(peer);
    _events.add(
      BleDiscoveryEvent(type: BleDiscoveryEventType.discovered, peer: peer),
    );
  }

  void emitLost(BlePeer peer) {
    _events.add(
      BleDiscoveryEvent(type: BleDiscoveryEventType.lost, peer: peer),
    );
  }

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
  Future<void> sendBytes(Uint8List data) async {}

  @override
  Future<void> sendText(String value) async {}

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

class _FakePeripheral implements BlePeripheralPacketChannel {
  final StreamController<Uint8List> _incoming =
      StreamController<Uint8List>.broadcast();
  final StreamController<bool> _subs = StreamController<bool>.broadcast();

  @override
  Stream<Uint8List> get incomingData => _incoming.stream;

  @override
  bool get isSubscribed => true;

  @override
  int get maxPayloadBytes => 509;

  @override
  Stream<bool> get subscriptionChanges => _subs.stream;

  @override
  Future<void> sendData(Uint8List data) async {}

  @override
  Future<void> dispose() async {
    await _incoming.close();
    await _subs.close();
  }
}

class _FakeDirectMessageService implements DirectMessageService {
  final StreamController<({String peerId, String username})> _identityUpdates =
      StreamController<({String peerId, String username})>.broadcast();
  final StreamController<ConnectionRequestPayload> _connectionRequests =
      StreamController<ConnectionRequestPayload>.broadcast();
  final StreamController<ChatMessage> _incomingMessages =
      StreamController<ChatMessage>.broadcast();

  final PeerAddressBook addressBook = PeerAddressBook();

  @override
  PeerAddressBook? get peerAddressBook => addressBook;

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
  }) async {}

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
  group('HomePage duplicate-device prevention', () {
    late _FakeDiscovery discovery;
    late Map<String, _FakeBleChannel> channels;
    late BlePacketTransport transport;
    late PhoneBleConnection bleConnection;
    late ConnectionRecoveryCoordinator recovery;

    setUp(() {
      discovery = _FakeDiscovery();
      channels = <String, _FakeBleChannel>{};
      final devConn = FlutterBluePlusDeviceConnection(
        channelFactory: (BluetoothDevice d) {
          final ch = _FakeBleChannel();
          channels[d.remoteId.str] = ch;
          return ch;
        },
      );
      bleConnection = PhoneBleConnection(deviceConnection: devConn);
      transport = BlePacketTransport(
        deviceConnection: devConn,
        peripheralChannel: _FakePeripheral(),
      );
      recovery = ConnectionRecoveryCoordinator(
        connection: bleConnection,
        maxAttempts: 1,
        initialDelay: const Duration(milliseconds: 10),
        minAttemptSpacing: Duration.zero,
      );
    });

    tearDown(() async {
      recovery.dispose();
      await transport.dispose();
      await bleConnection.dispose();
      await discovery.dispose();
    });

    testWidgets(
      'connect -> disconnect -> rediscovery with rotated MAC shows only one entry',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: HomePage(
              bleConnection: bleConnection,
              packetTransport: transport,
              discovery: discovery,
              connectionRecovery: recovery,
            ),
          ),
        );

        const peerMac1 = BlePeer(
          peerId: 'AA:BB:CC:DD:EE:01',
          displayName: 'Device B',
          username: 'Device B',
          deviceModel: 'Pixel 8',
          signalStrength: -50,
        );
        discovery.emitDiscovered(peerMac1);
        await tester.pump();
        expect(find.text('Device B'), findsOneWidget);

        // Connect to MAC 1.
        await tester.runAsync(() => transport.initializePeer(peerMac1.peerId));
        await tester.pump(Duration.zero);
        await tester.pump();
        expect(find.text('Disconnect'), findsOneWidget);
        expect(transport.hasChannel(peerMac1.peerId), isTrue);

        // While connected, scan cycle loses MAC 1 and discovers rotated MAC 2.
        discovery.emitLost(peerMac1);
        discovery.emitDiscovered(
          const BlePeer(
            peerId: 'AA:BB:CC:DD:EE:02',
            displayName: 'Device B',
            username: 'Device B',
            deviceModel: 'Pixel 8',
            signalStrength: -45,
          ),
        );
        await tester.pump();
        expect(find.text('Device B'), findsOneWidget);
        expect(find.text('Disconnect'), findsOneWidget);

        // Disconnect MAC 1 -> cleans stale channel and shows Connect (1 entry).
        await tester.runAsync(() async {
          channels[peerMac1.peerId]!.simulateDisconnect();
          await Future<void>.delayed(Duration.zero);
        });
        await tester.pump();
        expect(transport.hasChannel(peerMac1.peerId), isFalse);
        expect(find.text('Device B'), findsOneWidget);
        expect(find.text('Connect'), findsOneWidget);
        expect(find.text('Disconnect'), findsNothing);

        // Rediscover at MAC 3 -> reconciles in-place, still 1 entry.
        discovery.emitDiscovered(
          const BlePeer(
            peerId: 'AA:BB:CC:DD:EE:03',
            displayName: 'Device B',
            username: 'Device B',
            deviceModel: 'Pixel 8',
            signalStrength: -42,
          ),
        );
        await tester.pump(Duration.zero);
        await tester.pump();
        expect(find.text('Device B'), findsOneWidget);
        expect(find.text('Connect'), findsOneWidget);
      },
    );

    testWidgets(
      'repeated BLE discovery events never create duplicate peer entries',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: HomePage(
              bleConnection: bleConnection,
              packetTransport: transport,
              discovery: discovery,
            ),
          ),
        );

        for (var i = 0; i < 4; i++) {
          discovery.emitDiscovered(
            BlePeer(
              peerId: 'AA:BB:CC:DD:EE:10',
              displayName: 'Alice',
              username: 'Alice',
              deviceModel: 'Moto Edge',
              signalStrength: -50 - i,
            ),
          );
          await tester.pump();
        }

        expect(find.text('Alice'), findsOneWidget);
        expect(find.text('Connect'), findsOneWidget);
      },
    );

    testWidgets(
      'incoming peripheral connection request and BLE scan reconcile into one entry',
      (tester) async {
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

        directService.emitConnectionRequest(
          ConnectionRequestPayload(
            requestId: 'req-alice',
            senderNodeId: 'node-alice',
            senderUsername: 'Alice',
            senderIdentityPublicKey: 'alice-pub',
            timestamp: DateTime.now().toUtc(),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Accept'));
        await tester.pumpAndSettle();
        expect(find.text('Alice'), findsOneWidget);

        // BLE scanner discovers Alice's physical MAC while connected.
        discovery.emitDiscovered(
          const BlePeer(
            peerId: 'AA:BB:CC:DD:EE:22',
            displayName: 'Alice',
            username: 'Alice',
            deviceModel: 'Pixel 8',
          ),
        );
        await tester.pump();
        expect(find.text('Alice'), findsOneWidget);

        // Disconnect removes synthetic node-alice entry, then physical scan
        // leaves only one clean entry.
        await tester.tap(find.text('Disconnect'));
        await tester.pumpAndSettle();

        discovery.emitDiscovered(
          const BlePeer(
            peerId: 'AA:BB:CC:DD:EE:22',
            displayName: 'Alice',
            username: 'Alice',
            deviceModel: 'Pixel 8',
          ),
        );
        await tester.pump(Duration.zero);
        await tester.pump();
        expect(find.text('Alice'), findsOneWidget);
        expect(find.text('Connect'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          await directService.dispose();
        });
      },
    );
  });
}
