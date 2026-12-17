import 'dart:async';
import 'dart:io';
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
import 'package:offlink/domain/messaging/conversation.dart';
import 'package:offlink/domain/messaging/conversation_repository.dart';
import 'package:offlink/features/home_page.dart';
import 'package:offlink/features/settings/app_theme_controller.dart';
import 'package:offlink/features/settings/settings_page.dart';
import 'package:path/path.dart' as p;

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
  @override
  Stream<Uint8List> get incomingPackets => const Stream.empty();

  @override
  Stream<void> get disconnected => const Stream.empty();

  @override
  bool get isReady => false;

  @override
  int get maxPayloadBytes => 509;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> sendBytes(Uint8List data) async {}

  @override
  Future<void> sendText(String value) async {}

  @override
  Future<void> dispose() async {}
}

class _FakePeripheralChannel implements BlePeripheralPacketChannel {
  @override
  Stream<Uint8List> get incomingData => const Stream.empty();

  @override
  Stream<bool> get subscriptionChanges => const Stream.empty();

  @override
  bool get isSubscribed => true;

  @override
  int get maxPayloadBytes => 509;

  @override
  Future<void> sendData(Uint8List data) async {}

  @override
  Future<void> dispose() async {}
}

class _FakeConversationRepository implements ConversationRepository {
  _FakeConversationRepository(this._conversations);

  final List<Conversation> _conversations;
  final StreamController<List<Conversation>> _controller =
      StreamController<List<Conversation>>.broadcast();

  @override
  Future<List<Conversation>> getAllConversations() async => _conversations;

  @override
  Stream<List<Conversation>> watchAllConversations() =>
      Stream<List<Conversation>>.multi((sub) {
        sub.add(_conversations);
        _controller.stream.listen(sub.add);
      });

  @override
  Future<void> upsertConversation(Conversation conversation) async {}

  @override
  Future<Conversation?> getConversationById(String conversationId) async =>
      null;

  @override
  Future<Conversation?> getConversationByPeer(String peerNodeId) async => null;

  @override
  Future<void> markConversationAsRead(String conversationId) async {}

  @override
  Future<void> deleteConversation(String conversationId) async {}

  Future<void> dispose() async {
    await _controller.close();
  }
}

void main() {
  testWidgets(
    'HomePage renders NavigationBar tabs, unread badge, conversation search, and Settings',
    (tester) async {
      late Directory tempDir;
      late AppThemeController themeController;
      await tester.runAsync(() async {
        tempDir = await Directory.systemTemp.createTemp(
          'offlink_ui_prefs_test_',
        );
        themeController = AppThemeController(
          prefsFile: File(p.join(tempDir.path, 'offlink_ui_prefs.json')),
        );
        await themeController.initialize();
      });

      final discovery = _FakeDiscovery();
      final devConn = FlutterBluePlusDeviceConnection(
        channelFactory: (BluetoothDevice d) => _FakeBleChannel(),
      );
      final bleConnection = PhoneBleConnection(deviceConnection: devConn);
      final transport = BlePacketTransport(
        deviceConnection: devConn,
        peripheralChannel: _FakePeripheralChannel(),
      );

      final convRepo = _FakeConversationRepository([
        Conversation(
          id: 'node-alice',
          peerNodeId: 'node-alice',
          peerDisplayName: 'Alice',
          lastMessage: 'See you offline!',
          unreadCount: 3,
          updatedAt: DateTime.utc(2026, 12, 17, 9, 0),
        ),
        Conversation(
          id: 'node-bob',
          peerNodeId: 'node-bob',
          peerDisplayName: 'Bob',
          lastMessage: 'Ping check',
          unreadCount: 0,
          updatedAt: DateTime.utc(2026, 12, 17, 8, 30),
        ),
      ]);

      await tester.pumpWidget(
        MaterialApp(
          home: HomePage(
            bleConnection: bleConnection,
            packetTransport: transport,
            discovery: discovery,
            conversationRepository: convRepo,
            themeController: themeController,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Verify bottom navigation destinations and unread badge (3).
      expect(find.byType(NavigationBar), findsOneWidget);
      expect(find.text('Bluetooth Mesh'), findsOneWidget);
      expect(find.text('3'), findsWidgets);

      // Switch to Chats tab and verify conversation list & search.
      await tester.tap(find.text('Chats'));
      await tester.pumpAndSettle();
      expect(find.text('Alice'), findsOneWidget);
      expect(find.text('See you offline!'), findsOneWidget);
      expect(find.text('Bob'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'Alice');
      await tester.pumpAndSettle();
      expect(find.text('See you offline!'), findsOneWidget);
      expect(find.text('Bob'), findsNothing);

      // Open drawer and navigate to Settings, switch theme to Dark.
      await tester.tap(find.byTooltip('Open navigation menu'));
      await tester.pumpAndSettle();
      expect(find.text('Settings'), findsOneWidget);

      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(find.textContaining('schema v4'), findsOneWidget);

      await tester.tap(find.text('Dark'));
      await tester.pump();
      expect(themeController.value, ThemeMode.dark);

      await tester.scrollUntilVisible(
        find.textContaining('0.1.0-alpha.7'),
        200,
        scrollable: find.byType(Scrollable).last,
      );
      expect(find.textContaining('0.1.0-alpha.7'), findsOneWidget);

      // Verify persistence reload reads Dark mode.
      final reloaded = AppThemeController(
        prefsFile: File(p.join(tempDir.path, 'offlink_ui_prefs.json')),
      );
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await reloaded.initialize();
      });
      expect(reloaded.value, ThemeMode.dark);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        themeController.dispose();
        reloaded.dispose();
        await convRepo.dispose();
        await transport.dispose();
        await discovery.dispose();
        await bleConnection.dispose();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });
    },
  );
}
