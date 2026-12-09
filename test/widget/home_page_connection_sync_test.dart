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
import 'package:offlink/domain/lifecycle/connection_recovery_coordinator.dart';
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

class _FailingDeviceConnection extends FlutterBluePlusDeviceConnection {
  @override
  Future<void> connect(BlePeer peer) async {
    throw StateError('Simulated reconnect failure');
  }
}

void main() {
  group('P1 HomePage Connected-Peer State Synchronization', () {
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
      'syncs peer connected, disconnected, reconnect, and duplicate events',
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

        const peer = BlePeer(peerId: 'AA:BB:CC:DD:EE:10', displayName: 'Alice');
        discovery.emitDiscovered(peer);
        await tester.pump();

        // Discovery alone does NOT mark peer connected
        await tester.pump();
        expect(find.text('Connect'), findsOneWidget);
        expect(find.text('Disconnect'), findsNothing);

        // Initializing channel marks peer connected
        await tester.runAsync(() => transport.initializePeer(peer.peerId));
        await tester.pump(Duration.zero);
        await tester.pump();

        expect(find.text('Disconnect'), findsOneWidget);
        expect(find.text('Connect'), findsNothing);

        // Duplicate ready event does not duplicate UI tiles
        await tester.runAsync(() => transport.initializePeer(peer.peerId));
        await tester.pump(Duration.zero);
        await tester.pump();
        expect(find.text('Disconnect'), findsOneWidget);

        // Disconnect removes connected state
        await tester.runAsync(() async {
          channels[peer.peerId]!.simulateDisconnect();
          await Future<void>.delayed(Duration.zero);
        });
        await tester.pump();

        expect(find.text('Connect'), findsOneWidget);
        expect(find.text('Disconnect'), findsNothing);

        // Reconnect restores connected state
        await tester.runAsync(() => transport.initializePeer(peer.peerId));
        await tester.pump(Duration.zero);
        await tester.pump();

        expect(find.text('Disconnect'), findsOneWidget);
        expect(find.text('Connect'), findsNothing);

        // Scan-cycle lost while channel is ready does NOT evict connected peer
        discovery.emitLost(peer);
        await tester.pump(Duration.zero);
        await tester.pump();
        expect(find.text('Disconnect'), findsOneWidget);
      },
    );

    testWidgets(
      'clears stale peer state after recovery failure and disposes safely',
      (tester) async {
        final failingConn = PhoneBleConnection(
          deviceConnection: _FailingDeviceConnection(),
        );
        final failingRecovery = ConnectionRecoveryCoordinator(
          connection: failingConn,
          maxAttempts: 1,
          initialDelay: const Duration(milliseconds: 10),
          minAttemptSpacing: Duration.zero,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: HomePage(
              bleConnection: failingConn,
              packetTransport: transport,
              discovery: discovery,
              connectionRecovery: failingRecovery,
            ),
          ),
        );

        const peer = BlePeer(peerId: 'AA:BB:CC:DD:EE:11', displayName: 'Bob');
        discovery.emitDiscovered(peer);
        await tester.pump();

        await tester.runAsync(() => transport.initializePeer(peer.peerId));
        await tester.pump(Duration.zero);
        await tester.pump();
        expect(find.text('Disconnect'), findsOneWidget);

        failingRecovery.trackPeer(peer);
        channels[peer.peerId]!.simulateDisconnect();
        failingRecovery.onPeerDisconnected(peer.peerId);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.pump();

        expect(find.text('Connect'), findsOneWidget);
        expect(find.text('Disconnect'), findsNothing);

        // Unmount HomePage and verify late transport events do not throw
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.runAsync(() => transport.initializePeer(peer.peerId));
        await tester.pump(Duration.zero);

        failingRecovery.dispose();
        await failingConn.dispose();
      },
    );
  });
}
