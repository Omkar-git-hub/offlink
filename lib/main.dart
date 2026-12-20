import 'dart:async';

import 'package:flutter/material.dart';

import 'bluetooth/adaptive_ble_discovery.dart';
import 'bluetooth/ble_advertiser.dart';
import 'bluetooth/ble_packet_transport.dart';
import 'bluetooth/ble_peripheral_packet_channel.dart';
import 'bluetooth/flutter_blue_plus_device_connection.dart';
import 'bluetooth/phone_ble_connection.dart';
import 'bluetooth/phone_ble_discovery.dart';
import 'core/identity/node_id_generator.dart';
import 'crypto/identity/identity_key_service.dart';
import 'crypto/session/secure_session_service.dart';
import 'data/database/drift_conversation_repository.dart';
import 'data/database/drift_group_repository.dart';
import 'data/database/drift_message_repository.dart';
import 'data/database/drift_peer_security_repository.dart';
import 'data/database/drift_store_and_forward_repository.dart';
import 'data/database/offlink_database.dart';
import 'data/identity/flutter_secure_identity_storage.dart';
import 'data/identity/secure_identity_repository.dart';
import 'data/lifecycle/method_channel_background_service.dart';
import 'data/location/geolocator_location_provider.dart';
import 'domain/battery/adaptive_power_coordinator.dart';
import 'domain/group/group_message_service.dart';
import 'domain/group/group_repository.dart';
import 'domain/identity/identity_initialization_service.dart';
import 'domain/identity/identity_manager.dart';
import 'domain/identity/peer_address_book.dart';
import 'domain/lifecycle/app_lifecycle_coordinator.dart';
import 'domain/lifecycle/app_lifecycle_manager.dart';
import 'domain/lifecycle/connection_recovery_coordinator.dart';
import 'domain/lifecycle/pending_message_recovery_service.dart';
import 'domain/location/location_service.dart';
import 'domain/logging/app_log_entry.dart';
import 'domain/logging/app_log_service.dart';
import 'domain/mesh/mesh_packet_router.dart';
import 'domain/messaging/chat_message.dart';
import 'domain/messaging/conversation_repository.dart';
import 'domain/messaging/direct_message_service.dart';
import 'domain/messaging/message_repository.dart';
import 'domain/messaging/message_service.dart';
import 'domain/protocol/offlink_message_type.dart';
import 'domain/queue/store_and_forward_manager.dart';
import 'domain/security/flood_rate_limiter.dart';
import 'domain/security/peer_security_repository.dart';
import 'features/home_page.dart';
import 'features/onboarding/onboarding_page.dart';
import 'features/settings/app_theme_controller.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final identityRepository = SecureIdentityRepository(
    storage: FlutterSecureIdentityStorage(),
  );

  final identityKeyService = IdentityKeyService();

  final identityInitializationService = IdentityInitializationService(
    nodeIdGenerator: NodeIdGenerator(),
    keyService: identityKeyService,
  );

  final identityManager = IdentityManager(
    repository: identityRepository,
    keyService: identityKeyService,
    initializationService: identityInitializationService,
  );

  final identity = await identityManager.loadAndValidateIdentity();

  final bleDeviceConnection = const FlutterBluePlusDeviceConnection();

  final bleConnection = PhoneBleConnection(
    deviceConnection: bleDeviceConnection,
  );

  final peripheralChannel = FlutterBlePeripheralPacketChannel();

  final packetTransport = BlePacketTransport(
    deviceConnection: bleDeviceConnection,
    peripheralChannel: peripheralChannel,
  );

  final database = OfflinkDatabase();
  final messageRepository = DriftMessageRepository(database);
  final conversationRepository = DriftConversationRepository(database);
  final storeAndForwardRepository = DriftStoreAndForwardRepository(database);
  final groupRepository = DriftGroupRepository(database);
  final securityRepository = DriftPeerSecurityRepository(database);
  final floodRateLimiter = FloodRateLimiter();
  final peerAddressBook = PeerAddressBook(localNodeId: identity?.nodeId);

  final meshPacketRouter = MeshPacketRouter(
    transport: packetTransport,
    getLocalNodeId: () =>
        identityManager.currentIdentity?.nodeId ?? 'local-node',
    isPeerBlocked: securityRepository.isPeerBlocked,
    floodRateLimiter: floodRateLimiter,
    peerAddressBook: peerAddressBook,
    incomingPacketsWithSource: packetTransport.incomingPacketsWithSource,
  );

  final storeAndForwardManager = StoreAndForwardManager(
    repository: storeAndForwardRepository,
    transport: packetTransport,
    routingTable: meshPacketRouter.routingTable,
    getLocalNodeId: () =>
        identityManager.currentIdentity?.nodeId ?? 'local-node',
    getConnectedPeerIds: () => packetTransport.connectedPeerIds,
    peerAddressBook: peerAddressBook,
  );
  meshPacketRouter.storeAndForwardManager = storeAndForwardManager;

  final secureSessionService = SecureSessionService(
    identityKeyService: identityKeyService,
    getLocalNodeId: () =>
        identityManager.currentIdentity?.nodeId ?? 'local-node',
    peerAddressBook: peerAddressBook,
  );

  final messageService = DirectMessageService(
    packetTransport: meshPacketRouter,
    identityManager: identityManager,
    messageRepository: messageRepository,
    conversationRepository: conversationRepository,
    secureSessionService: secureSessionService,
    peerSecurityRepository: securityRepository,
    peerAddressBook: peerAddressBook,
  );

  final groupMessageService = GroupMessageService(
    packetTransport: meshPacketRouter,
    identityManager: identityManager,
    groupRepository: groupRepository,
    messageRepository: messageRepository,
    conversationRepository: conversationRepository,
    secureSessionService: secureSessionService,
    peerSecurityRepository: securityRepository,
    peerAddressBook: peerAddressBook,
  );

  final locationProvider = const GeolocatorLocationProvider();
  final locationService = LocationService(
    locationProvider: locationProvider,
    packetTransport: meshPacketRouter,
    identityManager: identityManager,
    secureSessionService: secureSessionService,
    messageRepository: messageRepository,
    conversationRepository: conversationRepository,
    groupRepository: groupRepository,
  );

  final backgroundService = MethodChannelBackgroundService();
  final lifecycleManager = AppLifecycleManager();
  final advertiser = FlutterBleAdvertiser(
    getUsername: () => identityManager.currentIdentity?.username,
  );
  final phoneDiscovery = PhoneBleDiscovery(advertiser: advertiser);
  final adaptiveDiscovery = AdaptiveBleDiscovery(
    underlying: phoneDiscovery,
    isPeerBlocked: securityRepository.isPeerBlockedSync,
  );

  final powerCoordinator = AdaptivePowerCoordinator(
    lifecycleManager: lifecycleManager,
    discovery: adaptiveDiscovery,
    getConnectedPeerIds: () => packetTransport.connectedPeerIds,
    hasActiveLiveLocation: () => locationService.hasActiveLiveSessions,
  );

  final connectionRecovery = ConnectionRecoveryCoordinator(
    connection: bleConnection,
    isPeerBlocked: securityRepository.isPeerBlockedSync,
    onPrepareChannel: (peerId) => packetTransport.initializePeer(peerId),
  );
  final pendingMessageRecovery = PendingMessageRecoveryService(
    messageService: messageService,
    messageRepository: messageRepository,
    peerAddressBook: peerAddressBook,
  );
  messageService.onPendingMessageQueued =
      pendingMessageRecovery.notifyPendingMessageQueued;
  packetTransport.onPeerDisconnected = (peerId) {
    meshPacketRouter.removePeer(peerId);
    connectionRecovery.onPeerDisconnected(peerId);
  };
  packetTransport.onPeerReady = (peerId) {
    meshPacketRouter.addDirectNeighbor(peerId);
    final resolvedNodeId = peerAddressBook.getNodeId(peerId);
    if (resolvedNodeId != null) {
      meshPacketRouter.addDirectNeighbor(resolvedNodeId);
      pendingMessageRecovery.onPeerOrRouteAvailable(resolvedNodeId);
    } else if (peerAddressBook.getPeerId(peerId) != null) {
      pendingMessageRecovery.onPeerOrRouteAvailable(peerId);
    }
  };
  final lifecycleCoordinator = AppLifecycleCoordinator(
    lifecycleManager: lifecycleManager,
    backgroundService: backgroundService,
    connectionRecovery: connectionRecovery,
    pendingMessageRecovery: pendingMessageRecovery,
    storeAndForwardManager: storeAndForwardManager,
    discovery: adaptiveDiscovery,
    powerCoordinator: powerCoordinator,
  );
  lifecycleCoordinator.initialize();

  final appLogService = AppLogService();
  await appLogService.initialize();

  final themeController = AppThemeController();
  await themeController.initialize();

  runApp(
    OfflinkApp(
      identityManager: identityManager,
      hasIdentity: identity != null,
      bleConnection: bleConnection,
      packetTransport: packetTransport,
      meshRouter: meshPacketRouter,
      discovery: adaptiveDiscovery,
      phoneDiscovery: phoneDiscovery,
      powerCoordinator: powerCoordinator,
      lifecycleCoordinator: lifecycleCoordinator,
      connectionRecovery: connectionRecovery,
      messageService: messageService,
      messageRepository: messageRepository,
      conversationRepository: conversationRepository,
      groupMessageService: groupMessageService,
      groupRepository: groupRepository,
      locationService: locationService,
      securityRepository: securityRepository,
      database: database,
      appLogService: appLogService,
      themeController: themeController,
      peerAddressBook: peerAddressBook,
    ),
  );
}

class OfflinkApp extends StatefulWidget {
  const OfflinkApp({
    super.key,
    required this.identityManager,
    required this.hasIdentity,
    required this.bleConnection,
    required this.packetTransport,
    this.meshRouter,
    this.discovery,
    this.phoneDiscovery,
    this.powerCoordinator,
    this.lifecycleCoordinator,
    this.connectionRecovery,
    required this.messageService,
    this.messageRepository,
    this.conversationRepository,
    this.groupMessageService,
    this.groupRepository,
    this.locationService,
    this.securityRepository,
    this.database,
    this.appLogService,
    this.themeController,
    this.peerAddressBook,
  });

  final IdentityManager identityManager;
  final bool hasIdentity;
  final PhoneBleConnection bleConnection;
  final BlePacketTransport packetTransport;
  final MeshPacketRouter? meshRouter;
  final AdaptiveBleDiscovery? discovery;
  final PhoneBleDiscovery? phoneDiscovery;
  final AdaptivePowerCoordinator? powerCoordinator;
  final AppLifecycleCoordinator? lifecycleCoordinator;
  final ConnectionRecoveryCoordinator? connectionRecovery;
  final MessageService messageService;
  final MessageRepository? messageRepository;
  final ConversationRepository? conversationRepository;
  final GroupMessageService? groupMessageService;
  final GroupRepository? groupRepository;
  final LocationService? locationService;
  final PeerSecurityRepository? securityRepository;
  final OfflinkDatabase? database;
  final AppLogService? appLogService;
  final AppThemeController? themeController;
  final PeerAddressBook? peerAddressBook;

  @override
  State<OfflinkApp> createState() => _OfflinkAppState();
}

class _OfflinkAppState extends State<OfflinkApp> {
  late bool _hasIdentity;
  late final AppThemeController _themeController;
  late final bool _ownsThemeController;
  final List<StreamSubscription<dynamic>> _logSubscriptions = [];

  @override
  void initState() {
    super.initState();
    _hasIdentity = widget.hasIdentity;
    if (widget.themeController != null) {
      _themeController = widget.themeController!;
      _ownsThemeController = false;
    } else {
      _themeController = AppThemeController();
      _ownsThemeController = true;
    }
    _attachAppLogObservers();
  }

  void _attachAppLogObservers() {
    final logger = widget.appLogService;
    if (logger == null) return;

    _logSubscriptions.add(
      widget.packetTransport.peerConnectionEvents.listen((event) {
        logger.info(
          AppLogCategory.ble,
          event.connected ? 'ble_peer_connected' : 'ble_peer_disconnected',
          event.connected
              ? 'Peer connected: ${event.peerId}'
              : 'Peer disconnected: ${event.peerId}',
          metadata: {'peerId': event.peerId},
        );
      }),
    );

    final recovery = widget.connectionRecovery;
    if (recovery != null) {
      _logSubscriptions.add(
        recovery.recoveryEvents.listen((event) {
          final isError =
              event.type == RecoveryEventType.failedAttempt ||
              event.type == RecoveryEventType.maxAttemptsReached;
          final level = isError
              ? AppLogLevel.error
              : (event.type == RecoveryEventType.paused
                    ? AppLogLevel.warning
                    : AppLogLevel.info);
          logger.log(
            level: level,
            category: AppLogCategory.recovery,
            event: 'recovery_${event.type.name}',
            message: 'Recovery ${event.type.name} for ${event.peerId}',
            metadata: {
              'peerId': event.peerId,
              'attempt': event.attempt,
              if (event.delay != null) 'delayMs': event.delay!.inMilliseconds,
              if (event.error != null) 'error': event.error!,
            },
          );
        }),
      );
    }

    final discovery = widget.discovery;
    if (discovery != null) {
      _logSubscriptions.add(
        discovery.discoveryEvents.listen((event) {
          logger.debug(
            AppLogCategory.discovery,
            'peer_${event.type.name}',
            'Peer ${event.type.name}: ${event.peer.peerId}',
            metadata: {
              'peerId': event.peer.peerId,
              'name': event.peer.displayName,
            },
          );
        }),
      );
    }

    final packetStream = widget.meshRouter != null
        ? widget.meshRouter!.incomingPackets
        : widget.packetTransport.incomingPackets;
    _logSubscriptions.add(
      packetStream.listen((packet) {
        logger.info(
          AppLogCategory.messaging,
          'packet_received',
          'Packet ${packet.messageType.value} received (${packet.messageId})',
          metadata: {
            'messageId': packet.messageId,
            'senderNodeId': packet.senderNodeId,
            'recipientNodeId': packet.recipientNodeId,
            'type': packet.messageType.value,
            'ttl': packet.ttl,
          },
        );
      }),
    );

    _logSubscriptions.add(
      widget.messageService.incomingMessages.listen((msg) {
        logger.info(
          AppLogCategory.messaging,
          'direct_message_received',
          'Direct message persisted (${msg.id})',
          metadata: {
            'messageId': msg.id,
            'conversationId': msg.conversationId,
            'senderNodeId': msg.senderNodeId,
            'status': msg.status.name,
          },
        );
      }),
    );

    final groupService = widget.groupMessageService;
    if (groupService != null) {
      _logSubscriptions.add(
        groupService.incomingGroupMessages.listen((msg) {
          logger.info(
            AppLogCategory.messaging,
            'group_message_received',
            'Group message persisted (${msg.id})',
            metadata: {
              'messageId': msg.id,
              'conversationId': msg.conversationId,
              'senderNodeId': msg.senderNodeId,
              'status': msg.status.name,
            },
          );
        }),
      );
    }

    final messageRepo = widget.messageRepository;
    if (messageRepo != null) {
      final knownStatuses = <String, ChatMessageStatus>{};
      var seeded = false;
      _logSubscriptions.add(
        messageRepo.watchAllMessages(limit: 50).listen((messages) {
          if (!seeded) {
            for (final msg in messages) {
              knownStatuses[msg.id] = msg.status;
            }
            seeded = true;
            return;
          }

          for (final msg in messages) {
            final prev = knownStatuses[msg.id];
            if (prev == msg.status) continue;
            knownStatuses[msg.id] = msg.status;

            if (msg.isOutgoing && prev == null) {
              logger.info(
                AppLogCategory.messaging,
                'outgoing_message_queued',
                'Outgoing message queued (${msg.id})',
                metadata: {
                  'messageId': msg.id,
                  'conversationId': msg.conversationId,
                  'recipientNodeId': msg.recipientNodeId,
                  'status': msg.status.name,
                },
              );
            } else if (msg.status == ChatMessageStatus.failed) {
              logger.error(
                AppLogCategory.messaging,
                'message_delivery_failed',
                'Message delivery failed (${msg.id})',
                metadata: {
                  'messageId': msg.id,
                  'conversationId': msg.conversationId,
                  'recipientNodeId': msg.recipientNodeId,
                },
              );
            } else if (msg.isOutgoing &&
                msg.status == ChatMessageStatus.delivered) {
              logger.info(
                AppLogCategory.messaging,
                'message_delivered',
                'Outgoing message delivered (${msg.id})',
                metadata: {
                  'messageId': msg.id,
                  'conversationId': msg.conversationId,
                  'recipientNodeId': msg.recipientNodeId,
                },
              );
            }
          }
        }),
      );
    }
  }

  Future<void> _createIdentity(String username) async {
    final identity = await widget.identityManager.createIdentity(
      username: username,
    );
    widget.peerAddressBook?.setLocalIdentity(localNodeId: identity.nodeId);

    if (!mounted) {
      return;
    }

    setState(() {
      _hasIdentity = true;
    });
  }

  @override
  void dispose() {
    for (final sub in _logSubscriptions) {
      sub.cancel();
    }
    _logSubscriptions.clear();
    widget.appLogService?.dispose();
    widget.lifecycleCoordinator?.dispose();
    widget.powerCoordinator?.dispose();
    widget.discovery?.dispose();
    widget.phoneDiscovery?.dispose();
    widget.locationService?.dispose();
    widget.groupMessageService?.dispose();
    widget.messageService.dispose();
    widget.meshRouter?.dispose();
    widget.packetTransport.dispose();
    widget.bleConnection.dispose();
    final secRepo = widget.securityRepository;
    if (secRepo is DriftPeerSecurityRepository) {
      secRepo.dispose();
    }
    if (_ownsThemeController) {
      _themeController.dispose();
    }
    widget.database?.close();
    super.dispose();
  }

  ThemeData _buildTheme(Brightness brightness) {
    final colorScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF1D6CE0),
      brightness: brightness,
    );
    return ThemeData(
      colorScheme: colorScheme,
      useMaterial3: true,
      appBarTheme: AppBarTheme(
        centerTitle: false,
        elevation: 0,
        scrolledUnderElevation: 1,
        backgroundColor: colorScheme.surface,
        foregroundColor: colorScheme.onSurface,
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: colorScheme.outlineVariant.withValues(alpha: 0.6),
          ),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: colorScheme.surfaceContainerHighest.withValues(alpha: 0.55),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(
            color: colorScheme.outlineVariant.withValues(alpha: 0.6),
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: colorScheme.primary, width: 1.5),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ThemeMode>(
      valueListenable: _themeController,
      builder: (context, themeMode, _) {
        return MaterialApp(
          title: 'Offlink',
          debugShowCheckedModeBanner: false,
          theme: _buildTheme(Brightness.light),
          darkTheme: _buildTheme(Brightness.dark),
          themeMode: themeMode,
          home: _hasIdentity
              ? HomePage(
                  bleConnection: widget.bleConnection,
                  packetTransport: widget.packetTransport,
                  meshRouter: widget.meshRouter,
                  discovery: widget.discovery,
                  powerCoordinator: widget.powerCoordinator,
                  lifecycleCoordinator: widget.lifecycleCoordinator,
                  connectionRecovery: widget.connectionRecovery,
                  identityManager: widget.identityManager,
                  messageService: widget.messageService,
                  messageRepository: widget.messageRepository,
                  conversationRepository: widget.conversationRepository,
                  groupMessageService: widget.groupMessageService,
                  groupRepository: widget.groupRepository,
                  locationService: widget.locationService,
                  securityRepository: widget.securityRepository,
                  appLogService: widget.appLogService,
                  themeController: _themeController,
                )
              : OnboardingPage(onContinue: _createIdentity),
        );
      },
    );
  }
}
