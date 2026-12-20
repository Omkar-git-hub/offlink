import 'dart:async';

import 'package:flutter/material.dart';

import '../bluetooth/adaptive_ble_discovery.dart';
import '../bluetooth/ble_discovery_event.dart';
import '../bluetooth/ble_models.dart';
import '../bluetooth/ble_packet_transport.dart';
import '../bluetooth/ble_peer_reconciler.dart';
import '../bluetooth/discovery.dart';
import '../bluetooth/phone_ble_connection.dart';
import '../bluetooth/phone_ble_discovery.dart';
import '../domain/battery/adaptive_power_coordinator.dart';
import '../domain/group/group.dart';
import '../domain/group/group_member.dart';
import '../domain/group/group_message_service.dart';
import '../domain/group/group_repository.dart';
import '../domain/identity/identity_manager.dart';
import '../domain/lifecycle/app_lifecycle_coordinator.dart';
import '../domain/lifecycle/connection_recovery_coordinator.dart';
import '../domain/logging/app_log_entry.dart';
import '../domain/logging/app_log_service.dart';
import '../bluetooth/ble_packet_channel.dart';
import '../domain/mesh/mesh_packet_router.dart';
import '../domain/messaging/conversation.dart';
import '../domain/messaging/conversation_repository.dart';
import '../domain/messaging/direct_message_service.dart';
import '../domain/messaging/message_repository.dart';
import '../domain/messaging/message_service.dart';
import '../domain/location/location_service.dart';
import '../domain/protocol/connection_payload.dart';
import '../domain/protocol/offlink_message_type.dart';
import '../domain/protocol/offlink_packet.dart';
import '../domain/security/peer_security_repository.dart';
import '../domain/security/safety_fingerprint_generator.dart';
import '../domain/security/trust_status.dart';
import 'chat/chat_page.dart';
import 'chat/group_chat_page.dart';
import 'conversations/conversations_view.dart';
import 'logs/app_logs_page.dart';
import 'logs/chat_logs_page.dart';
import 'settings/app_theme_controller.dart';
import 'settings/settings_page.dart';

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.bleConnection,
    required this.packetTransport,
    this.meshRouter,
    this.discovery,
    this.lifecycleCoordinator,
    this.connectionRecovery,
    this.powerCoordinator,
    this.identityManager,
    this.messageService,
    this.messageRepository,
    this.conversationRepository,
    this.groupMessageService,
    this.groupRepository,
    this.locationService,
    this.securityRepository,
    this.appLogService,
    this.themeController,
  });

  final PhoneBleConnection bleConnection;
  final BlePacketTransport packetTransport;
  final MeshPacketRouter? meshRouter;
  final BleDiscovery? discovery;
  final AppLifecycleCoordinator? lifecycleCoordinator;
  final ConnectionRecoveryCoordinator? connectionRecovery;
  final AdaptivePowerCoordinator? powerCoordinator;
  final IdentityManager? identityManager;
  final MessageService? messageService;
  final MessageRepository? messageRepository;
  final ConversationRepository? conversationRepository;
  final GroupMessageService? groupMessageService;
  final GroupRepository? groupRepository;
  final LocationService? locationService;
  final PeerSecurityRepository? securityRepository;
  final AppLogService? appLogService;
  final AppThemeController? themeController;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late final BleDiscovery _discovery;

  StreamSubscription<BleDiscoveryEvent>? _discoverySubscription;
  StreamSubscription<dynamic>? _connectionSubscription;
  StreamSubscription<({String peerId, bool connected})>?
  _transportConnectionSubscription;
  StreamSubscription<RecoveryEvent>? _recoverySubscription;
  StreamSubscription<List<BlockedPeer>>? _blockedPeersSubscription;
  StreamSubscription<({String peerId, String username})>?
  _peerIdentitySubscription;
  StreamSubscription<ConnectionRequestPayload>? _connectionRequestSubscription;

  final List<BlePeer> _nearbyPeers = [];
  final Set<String> _connectingPeerIds = {};
  final Set<String> _connectedPeerIds = {};
  final Set<String> _reconnectingPeerIds = {};
  final Set<String> _blockedPeerIds = {};

  int _selectedTabIndex = 0;
  bool _isScanning = false;
  bool _isAdvertising = false;
  bool _isStartingBle = false;
  bool _isDisposed = false;

  String? _errorMessage;

  @override
  void initState() {
    super.initState();

    widget.lifecycleCoordinator?.initialize();

    _blockedPeersSubscription = widget.securityRepository
        ?.watchBlockedPeers()
        .listen((blocked) {
          if (!mounted || _isDisposed) return;
          setState(() {
            _blockedPeerIds.clear();
            _blockedPeerIds.addAll(blocked.map((p) => p.nodeId));
          });
        });

    if (widget.messageService is DirectMessageService) {
      final directService = widget.messageService as DirectMessageService;
      _peerIdentitySubscription = directService.peerIdentityUpdates.listen((
        update,
      ) {
        if (!mounted || _isDisposed) return;
        setState(() {
          final idx = _nearbyPeers.indexWhere((p) => p.peerId == update.peerId);
          if (idx != -1) {
            _nearbyPeers[idx] = _nearbyPeers[idx].copyWith(
              displayName: update.username,
              username: update.username,
            );
          }
        });
      });

      _connectionRequestSubscription = directService.incomingConnectionRequests
          .listen(_handleIncomingConnectionRequest);
    }

    _discovery = widget.discovery ?? PhoneBleDiscovery();

    _discoverySubscription = _discovery.discoveryEvents.listen(
      _handleDiscoveryEvent,
    );

    _connectedPeerIds.addAll(widget.packetTransport.connectedPeerIds);

    _transportConnectionSubscription = widget
        .packetTransport
        .peerConnectionEvents
        .listen(_handleTransportPeerConnectionEvent);

    _recoverySubscription = widget.connectionRecovery?.recoveryEvents.listen(
      _handleRecoveryEvent,
    );

    _connectionSubscription = widget.bleConnection.connectionStates.listen((_) {
      if (!mounted || _isDisposed) {
        return;
      }

      setState(() {});
    });

    _startBle();
  }

  Future<void> _startBle() async {
    if (_isDisposed || _isStartingBle) {
      return;
    }

    _isStartingBle = true;

    if (mounted) {
      setState(() {
        _errorMessage = null;
      });
    }

    try {
      await _discovery.startAdvertising();

      if (_isDisposed) {
        return;
      }

      if (mounted) {
        setState(() {
          _isAdvertising = true;
        });
      }
    } catch (error) {
      widget.appLogService?.error(
        AppLogCategory.ble,
        'ble_advertising_failed',
        'Unable to start BLE advertising',
        metadata: {'error': error.toString()},
      );
      if (mounted) {
        setState(() {
          _isAdvertising = false;
          _errorMessage = 'Unable to start BLE advertising: $error';
        });
      }
    }

    try {
      await _discovery.startScanning();

      if (_isDisposed) {
        return;
      }

      if (mounted) {
        setState(() {
          _isScanning = true;
        });
      }
    } catch (error) {
      widget.appLogService?.error(
        AppLogCategory.ble,
        'ble_scanning_failed',
        'Unable to start BLE scanning',
        metadata: {'error': error.toString()},
      );
      if (mounted) {
        setState(() {
          _isScanning = false;
          _errorMessage = 'Unable to start BLE scanning: $error';
        });
      }
    } finally {
      _isStartingBle = false;
    }
  }

  void _handleTransportPeerConnectionEvent(
    ({String peerId, bool connected}) event,
  ) {
    if (!mounted || _isDisposed) {
      return;
    }

    final matchingIds = <String>{event.peerId};
    for (final peer in _nearbyPeers) {
      if (peer.peerId == event.peerId || peer.nodeId == event.peerId) {
        matchingIds.add(peer.peerId);
      }
    }

    var changed = false;
    if (event.connected) {
      if (!widget.packetTransport.hasChannel(event.peerId)) {
        return;
      }
      for (final id in matchingIds) {
        if (_connectedPeerIds.add(id)) {
          changed = true;
        }
        if (_connectingPeerIds.remove(id)) {
          changed = true;
        }
        if (_reconnectingPeerIds.remove(id)) {
          changed = true;
        }
      }
    } else {
      for (final id in matchingIds) {
        if (_connectedPeerIds.remove(id)) {
          changed = true;
        }
        if (_connectingPeerIds.remove(id)) {
          changed = true;
        }
        if (_reconnectingPeerIds.remove(id)) {
          changed = true;
        }
      }
      final beforeCount = _nearbyPeers.length;
      _nearbyPeers.removeWhere(
        (p) =>
            matchingIds.contains(p.peerId) &&
            p.nodeId != null &&
            p.peerId == p.nodeId,
      );
      if (_nearbyPeers.length != beforeCount) {
        changed = true;
      }
    }

    if (changed) {
      setState(() {});
    }
  }

  String? _resolvePeerNodeId(String peerId) {
    final service = widget.messageService;
    if (service is DirectMessageService) {
      return service.peerAddressBook?.getNodeId(peerId);
    }
    return null;
  }

  bool _isPeerSessionActive(String peerId) {
    return _connectedPeerIds.contains(peerId) ||
        _connectingPeerIds.contains(peerId) ||
        _reconnectingPeerIds.contains(peerId) ||
        widget.packetTransport.hasChannel(peerId);
  }

  Set<String> _allIdentifiersForPeer(BlePeer peer) {
    final ids = <String>{peer.peerId};
    if (peer.nodeId != null && peer.nodeId!.isNotEmpty) {
      ids.add(peer.nodeId!);
    }
    final mappedNodeId = _resolvePeerNodeId(peer.peerId);
    if (mappedNodeId != null && mappedNodeId.isNotEmpty) {
      ids.add(mappedNodeId);
    }
    return ids;
  }

  void _handleRecoveryEvent(RecoveryEvent event) {
    if (!mounted || _isDisposed) {
      return;
    }
    if (event.type == RecoveryEventType.scheduled ||
        event.type == RecoveryEventType.attemptStarted ||
        event.type == RecoveryEventType.failedAttempt) {
      if (_reconnectingPeerIds.add(event.peerId)) {
        setState(() {});
      }
      return;
    }
    if (event.type == RecoveryEventType.succeeded) {
      if (_reconnectingPeerIds.remove(event.peerId)) {
        setState(() {});
      }
      return;
    }
    if (event.type == RecoveryEventType.maxAttemptsReached ||
        event.type == RecoveryEventType.cancelled) {
      _reconnectingPeerIds.remove(event.peerId);
      if (widget.packetTransport.hasChannel(event.peerId)) {
        setState(() {});
        return;
      }
      final removedConnected = _connectedPeerIds.remove(event.peerId);
      final removedConnecting = _connectingPeerIds.remove(event.peerId);
      if (removedConnected || removedConnecting) {
        setState(() {});
      } else {
        setState(() {});
      }
    }
  }

  void _handleDiscoveryEvent(BleDiscoveryEvent event) {
    if (!mounted || _isDisposed) {
      return;
    }

    setState(() {
      if (event.type == BleDiscoveryEventType.discovered) {
        final hadExisting = _nearbyPeers.any(
          (peer) => BlePeerReconciler.isSameDevice(
            peer,
            event.peer,
            resolveNodeId: _resolvePeerNodeId,
          ),
        );
        BlePeerReconciler.upsert(
          _nearbyPeers,
          event.peer,
          isPeerActive: _isPeerSessionActive,
          resolveNodeId: _resolvePeerNodeId,
        );
        if (!hadExisting) {
          _resolveCachedPeerName(event.peer);
        }
      } else if (event.type == BleDiscoveryEventType.lost) {
        if (!widget.packetTransport.hasChannel(event.peer.peerId)) {
          _nearbyPeers.removeWhere((peer) => peer.peerId == event.peer.peerId);
          _connectingPeerIds.remove(event.peer.peerId);
          _connectedPeerIds.remove(event.peer.peerId);
          _reconnectingPeerIds.remove(event.peer.peerId);
        }
      }
    });
  }

  Future<void> _resolveCachedPeerName(BlePeer peer) async {
    final repo = widget.conversationRepository;
    if (repo == null) return;
    try {
      final conversation = await repo.getConversationByPeer(peer.peerId);
      if (conversation != null &&
          conversation.peerDisplayName.isNotEmpty &&
          !conversation.peerDisplayName.startsWith('Peer ')) {
        if (!mounted || _isDisposed) return;
        setState(() {
          final idx = _nearbyPeers.indexWhere((p) => p.peerId == peer.peerId);
          if (idx != -1 && _nearbyPeers[idx].username == null) {
            _nearbyPeers[idx] = _nearbyPeers[idx].copyWith(
              displayName: conversation.peerDisplayName,
              username: conversation.peerDisplayName,
            );
          }
        });
      }
    } catch (_) {}
  }

  void _handleIncomingConnectionRequest(ConnectionRequestPayload request) {
    if (!mounted || _isDisposed) return;
    final directService = widget.messageService;
    if (directService is! DirectMessageService) return;

    if (_blockedPeerIds.contains(request.senderNodeId)) {
      directService.respondToConnectionRequest(
        request: request,
        peerId: request.senderNodeId,
        accept: false,
        reason: 'Blocked',
      );
      return;
    }

    final fromPeerId =
        directService.peerAddressBook?.getPeerId(request.senderNodeId) ??
        request.senderNodeId;

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        return AlertDialog(
          icon: const Icon(
            Icons.bluetooth_searching,
            size: 36,
            color: Colors.blue,
          ),
          title: const Text('Connection Request'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${request.senderUsername} wants to connect with you.',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              Text(
                'Safety fingerprint:\n${SafetyFingerprintGenerator.formatShortKey(request.senderIdentityPublicKey)}',
                style: Theme.of(dialogCtx).textTheme.bodySmall,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(dialogCtx).pop();
                directService.respondToConnectionRequest(
                  request: request,
                  peerId: fromPeerId,
                  accept: false,
                  reason: 'User declined connection request',
                );
              },
              child: const Text('Decline'),
            ),
            FilledButton(
              onPressed: () async {
                Navigator.of(dialogCtx).pop();
                await directService.respondToConnectionRequest(
                  request: request,
                  peerId: fromPeerId,
                  accept: true,
                );

                if (!mounted || _isDisposed) return;
                widget.connectionRecovery?.onPeerConnected(fromPeerId);
                widget.meshRouter?.addDirectNeighbor(fromPeerId);

                setState(() {
                  _connectedPeerIds.add(fromPeerId);
                  _connectingPeerIds.remove(fromPeerId);
                  _reconnectingPeerIds.remove(fromPeerId);
                  BlePeerReconciler.upsert(
                    _nearbyPeers,
                    BlePeer(
                      peerId: fromPeerId,
                      displayName: request.senderUsername,
                      username: request.senderUsername,
                      nodeId: request.senderNodeId,
                    ),
                    isPeerActive: _isPeerSessionActive,
                    resolveNodeId: _resolvePeerNodeId,
                  );
                });

                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text('Connected to ${request.senderUsername}!'),
                  ),
                );
              },
              child: const Text('Accept'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _connectToPeer(BlePeer peer) async {
    if (_isDisposed ||
        _connectingPeerIds.contains(peer.peerId) ||
        _connectedPeerIds.contains(peer.peerId)) {
      return;
    }

    setState(() {
      _errorMessage = null;
      _connectingPeerIds.add(peer.peerId);
    });

    try {
      debugPrint('[Offlink BLE] Connecting to peer: ${peer.peerId}');

      await widget.bleConnection.connect(peer);
      widget.connectionRecovery?.onPeerConnected(peer.peerId);
      widget.connectionRecovery?.trackPeer(peer);

      debugPrint('[Offlink Packet] Initializing channel for: ${peer.peerId}');

      await widget.packetTransport.initializePeer(peer.peerId);
      widget.meshRouter?.addDirectNeighbor(peer.peerId);

      if (widget.messageService is DirectMessageService) {
        final directService = widget.messageService as DirectMessageService;
        final response = await directService.sendConnectionRequest(
          peerId: peer.peerId,
        );

        if (!response.accepted) {
          await widget.bleConnection.disconnect(peer.peerId);
          await widget.packetTransport.removePeer(peer.peerId);
          if (!mounted || _isDisposed) return;
          setState(() {
            _connectingPeerIds.remove(peer.peerId);
            _connectedPeerIds.remove(peer.peerId);
            _errorMessage =
                '${peer.displayName} declined the connection request${response.reason != null ? ": ${response.reason}" : "."}';
          });
          return;
        }

        if (!mounted || _isDisposed) {
          return;
        }

        widget.lifecycleCoordinator?.pendingMessageRecovery
            .onPeerOrRouteAvailable(peer.peerId);

        setState(() {
          _connectingPeerIds.remove(peer.peerId);
          _reconnectingPeerIds.remove(peer.peerId);
          _connectedPeerIds.add(peer.peerId);
          BlePeerReconciler.upsert(
            _nearbyPeers,
            peer.copyWith(
              displayName: response.responderUsername,
              username: response.responderUsername,
              nodeId: response.responderNodeId,
            ),
            isPeerActive: _isPeerSessionActive,
            resolveNodeId: _resolvePeerNodeId,
          );
        });

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Connected to ${response.responderUsername}!'),
          ),
        );
      } else {
        if (!mounted || _isDisposed) {
          return;
        }

        setState(() {
          _connectingPeerIds.remove(peer.peerId);
          _connectedPeerIds.add(peer.peerId);
        });
      }

      debugPrint('[Offlink BLE] Connected to peer: ${peer.peerId}');
      debugPrint('[Offlink Packet] Packet channel ready: ${peer.peerId}');
    } catch (error) {
      if (!mounted || _isDisposed) {
        return;
      }

      try {
        await widget.bleConnection.disconnect(peer.peerId);
        await widget.packetTransport.removePeer(peer.peerId);
      } catch (_) {
        // Ignore cleanup failure.
      }

      final String userFriendlyError;
      if (error is OfflinkBleServiceNotFoundException) {
        userFriendlyError =
            'Unable to connect to ${peer.displayName}: Offlink BLE service was not found on the remote device. Ensure Offlink is open and running on the other device.';
      } else if (error is TimeoutException) {
        userFriendlyError =
            'Connection request to ${peer.displayName} timed out. No response received from the other device.';
      } else {
        userFriendlyError = 'Unable to connect to ${peer.displayName}: $error';
      }

      setState(() {
        _connectingPeerIds.remove(peer.peerId);
        _connectedPeerIds.remove(peer.peerId);
        _errorMessage = userFriendlyError;
      });

      debugPrint('[Offlink BLE] Connection failed for ${peer.peerId}: $error');
      widget.appLogService?.error(
        AppLogCategory.ble,
        'ble_connect_failed',
        'Connection failed for peer ${peer.peerId}',
        metadata: {'peerId': peer.peerId, 'error': error.toString()},
      );
    }
  }

  Future<void> _disconnectFromPeer(BlePeer peer) async {
    if (_isDisposed || !_connectedPeerIds.contains(peer.peerId)) {
      return;
    }

    try {
      debugPrint('[Offlink BLE] Disconnecting from peer: ${peer.peerId}');

      final peerIdentifiers = _allIdentifiersForPeer(peer);
      for (final id in peerIdentifiers) {
        widget.connectionRecovery?.untrackPeer(id);
        widget.meshRouter?.removePeer(id);
        await widget.packetTransport.removePeer(id);
      }

      await widget.bleConnection.disconnect(peer.peerId);

      if (!mounted || _isDisposed) {
        return;
      }

      setState(() {
        _connectedPeerIds.removeAll(peerIdentifiers);
        _connectingPeerIds.removeAll(peerIdentifiers);
        _reconnectingPeerIds.removeAll(peerIdentifiers);
        if (peer.nodeId != null && peer.peerId == peer.nodeId) {
          _nearbyPeers.removeWhere((p) => p.peerId == peer.peerId);
        }
      });

      debugPrint('[Offlink BLE] Disconnected from peer: ${peer.peerId}');
    } catch (error) {
      if (!mounted || _isDisposed) {
        return;
      }

      setState(() {
        _errorMessage = 'Unable to disconnect from ${peer.displayName}: $error';
      });
      widget.appLogService?.error(
        AppLogCategory.ble,
        'ble_disconnect_failed',
        'Disconnect failed for peer ${peer.peerId}',
        metadata: {'peerId': peer.peerId, 'error': error.toString()},
      );
    }
  }

  void _openChat(BlePeer peer) {
    final messageService = widget.messageService;
    if (messageService == null) {
      return;
    }

    var effectivePeer = peer;
    if (peer.nodeId == null && messageService is DirectMessageService) {
      final nodeId = messageService.peerAddressBook?.getNodeId(peer.peerId);
      if (nodeId != null) {
        effectivePeer = peer.copyWith(nodeId: nodeId);
      }
    }

    widget.conversationRepository?.markConversationAsRead(
      effectivePeer.nodeId ?? effectivePeer.peerId,
    );

    final initialConnected =
        _connectedPeerIds.contains(peer.peerId) ||
        (effectivePeer.nodeId != null &&
            _connectedPeerIds.contains(effectivePeer.nodeId));
    final connectionStream = widget.packetTransport.peerConnectionEvents
        .where(
          (event) =>
              event.peerId == peer.peerId ||
              (effectivePeer.nodeId != null &&
                  event.peerId == effectivePeer.nodeId),
        )
        .map((event) => event.connected);

    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => ChatPage(
          peer: effectivePeer,
          messageService: messageService,
          messageRepository: widget.messageRepository,
          locationService: widget.locationService,
          securityRepository: widget.securityRepository,
          isConnected: initialConnected,
          connectionStateStream: connectionStream,
        ),
      ),
    );
  }

  Future<void> _openConversation(Conversation conv) async {
    await widget.conversationRepository?.markConversationAsRead(conv.id);

    if (conv.id.startsWith('group-')) {
      final groupId = conv.id.substring('group-'.length);
      final group = await widget.groupRepository?.getGroup(groupId);
      if (group != null && mounted) {
        _openGroupChat(group);
      }
      return;
    }

    String resolvedPeerId = conv.peerNodeId;
    for (final p in _nearbyPeers) {
      if (p.nodeId == conv.peerNodeId || p.peerId == conv.peerNodeId) {
        resolvedPeerId = p.peerId;
        break;
      }
    }
    if (resolvedPeerId == conv.peerNodeId &&
        widget.messageService is DirectMessageService) {
      final bookPeerId = (widget.messageService as DirectMessageService)
          .peerAddressBook
          ?.getPeerId(conv.peerNodeId);
      if (bookPeerId != null) {
        resolvedPeerId = bookPeerId;
      }
    }

    if (!mounted) return;
    _openChat(
      BlePeer(
        peerId: resolvedPeerId,
        displayName: conv.peerDisplayName,
        nodeId: conv.peerNodeId,
      ),
    );
  }

  bool _isConversationPeerConnected(Conversation conv) {
    if (_connectedPeerIds.contains(conv.peerNodeId)) {
      return true;
    }
    for (final p in _nearbyPeers) {
      if ((p.nodeId == conv.peerNodeId || p.peerId == conv.peerNodeId) &&
          _connectedPeerIds.contains(p.peerId)) {
        return true;
      }
    }
    return false;
  }

  void _openGroupChat(Group group) {
    if (widget.groupMessageService == null || widget.groupRepository == null) {
      return;
    }

    final localNodeId =
        widget.identityManager?.currentIdentity?.nodeId ?? 'local-node';

    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => GroupChatPage(
          group: group,
          groupMessageService: widget.groupMessageService!,
          groupRepository: widget.groupRepository!,
          messageRepository: widget.messageRepository,
          locationService: widget.locationService,
          localNodeId: localNodeId,
        ),
      ),
    );
  }

  Future<void> _promptCreateGroup() async {
    final nameCtrl = TextEditingController();
    final selectedPeerIds = <String>{};

    final created = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              title: const Text('Create New Group'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Group Name',
                      hintText: 'e.g. Field Team',
                    ),
                  ),
                  const SizedBox(height: 16),
                  const Text('Select Members:'),
                  const SizedBox(height: 8),
                  if (_nearbyPeers.isEmpty)
                    const Text(
                      'No nearby peers discovered yet.',
                      style: TextStyle(
                        fontSize: 12,
                        fontStyle: FontStyle.italic,
                      ),
                    )
                  else
                    ..._nearbyPeers.map((peer) {
                      final isSelected = selectedPeerIds.contains(peer.peerId);
                      return CheckboxListTile(
                        value: isSelected,
                        dense: true,
                        title: Text(peer.displayName),
                        subtitle: Text(peer.peerId),
                        onChanged: (val) {
                          setDialogState(() {
                            if (val == true) {
                              selectedPeerIds.add(peer.peerId);
                            } else {
                              selectedPeerIds.remove(peer.peerId);
                            }
                          });
                        },
                      );
                    }),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  child: const Text('Create'),
                ),
              ],
            );
          },
        );
      },
    );

    if (created == true && nameCtrl.text.trim().isNotEmpty) {
      final initialMembers = selectedPeerIds.map((peerId) {
        final peer = _nearbyPeers.firstWhere((p) => p.peerId == peerId);
        final effectiveNodeId =
            peer.nodeId ??
            (widget.messageService is DirectMessageService
                ? (widget.messageService as DirectMessageService)
                      .peerAddressBook
                      ?.getNodeId(peer.peerId)
                : null) ??
            peer.peerId;
        return GroupMember(
          groupId: '',
          memberNodeId: effectiveNodeId,
          memberDisplayName: peer.displayName,
          role: GroupMemberRole.member,
          joinedAt: DateTime.now().toUtc(),
        );
      }).toList();

      final newGroup = await widget.groupMessageService!.createGroup(
        name: nameCtrl.text.trim(),
        initialMembers: initialMembers,
      );

      if (mounted) {
        _openGroupChat(newGroup);
      }
    }
  }

  Future<void> _sendTestPacket(BlePeer peer) async {
    final identity = widget.identityManager?.currentIdentity;
    final senderNodeId = identity?.nodeId ?? 'node-local';
    final username = identity?.username ?? 'Offlink User';

    final packet = OfflinkPacket(
      messageId: 'ping-${DateTime.now().millisecondsSinceEpoch}',
      senderNodeId: senderNodeId,
      recipientNodeId: peer.peerId,
      messageType: OfflinkMessageType.text,
      timestamp: DateTime.now().toUtc(),
      ttl: 3,
      payload: 'Ping from $username',
    );

    try {
      final transport = widget.meshRouter ?? widget.packetTransport;
      await transport.sendPacket(peerId: peer.peerId, packet: packet);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Packet sent to ${peer.displayName}')),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to send packet: $error'),
            backgroundColor: Theme.of(context).colorScheme.error,
          ),
        );
      }
    }
  }

  Future<void> _refreshNearbyPeers() async {
    if (_isDisposed) {
      return;
    }

    setState(() {
      _errorMessage = null;
    });

    final discovery = _discovery;
    if (discovery is AdaptiveBleDiscovery) {
      await discovery.triggerImmediateScan();
    } else {
      await discovery.completeScanCycle();
    }
  }

  @override
  void dispose() {
    _isDisposed = true;

    _discoverySubscription?.cancel();
    _connectionSubscription?.cancel();
    _transportConnectionSubscription?.cancel();
    _recoverySubscription?.cancel();
    _blockedPeersSubscription?.cancel();
    _peerIdentitySubscription?.cancel();
    _connectionRequestSubscription?.cancel();

    if (widget.discovery == null) {
      final discovery = _discovery;
      if (discovery is PhoneBleDiscovery) {
        discovery.dispose();
      } else if (discovery is AdaptiveBleDiscovery) {
        discovery.dispose();
      }
    }

    super.dispose();
  }

  Future<void> _showBlockedPeersSheet() async {
    final repo = widget.securityRepository;
    if (repo == null) return;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) {
        return StreamBuilder<List<BlockedPeer>>(
          stream: repo.watchBlockedPeers(),
          builder: (context, snapshot) {
            final blockedList = snapshot.data ?? [];
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      child: Row(
                        children: [
                          const Icon(Icons.block, size: 24),
                          const SizedBox(width: 12),
                          Text(
                            'Blocked Peers',
                            style: Theme.of(context).textTheme.titleLarge,
                          ),
                          const Spacer(),
                          IconButton(
                            icon: const Icon(Icons.close),
                            onPressed: () => Navigator.of(sheetContext).pop(),
                          ),
                        ],
                      ),
                    ),
                    const Divider(),
                    if (blockedList.isEmpty)
                      const Padding(
                        padding: EdgeInsets.all(24),
                        child: Center(child: Text('No blocked peers')),
                      )
                    else
                      Flexible(
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: blockedList.length,
                          itemBuilder: (context, index) {
                            final peer = blockedList[index];
                            final shortId = peer.nodeId.length > 12
                                ? '${peer.nodeId.substring(0, 12)}...'
                                : peer.nodeId;
                            return ListTile(
                              leading: const CircleAvatar(
                                child: Icon(Icons.person_off),
                              ),
                              title: Text(shortId),
                              subtitle: Text(peer.reason),
                              trailing: TextButton(
                                onPressed: () async {
                                  await repo.unblockPeer(peer.nodeId);
                                  if (mounted) {
                                    ScaffoldMessenger.of(
                                      this.context,
                                    ).showSnackBar(
                                      SnackBar(
                                        content: Text('Unblocked $shortId'),
                                      ),
                                    );
                                  }
                                },
                                child: const Text('Unblock'),
                              ),
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  int _totalUnreadCount(List<Conversation> conversations) {
    var total = 0;
    for (final c in conversations) {
      total += c.unreadCount;
    }
    return total;
  }

  void _openSettings() {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SettingsPage(
          themeController: widget.themeController,
          identityManager: widget.identityManager,
          appLogService: widget.appLogService,
          securityRepository: widget.securityRepository,
          messageRepository: widget.messageRepository,
          conversationRepository: widget.conversationRepository,
          groupRepository: widget.groupRepository,
          onOpenBlockedPeers: widget.securityRepository != null
              ? () {
                  Navigator.of(context).pop();
                  _showBlockedPeersSheet();
                }
              : null,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final unreadStream =
        widget.conversationRepository?.watchAllConversations() ??
        Stream.value(const <Conversation>[]);

    final titleText = switch (_selectedTabIndex) {
      1 => 'Chats',
      2 => 'Groups',
      _ => 'Offlink',
    };

    return StreamBuilder<List<Conversation>>(
      stream: unreadStream,
      builder: (context, convSnapshot) {
        final unreadCount = _totalUnreadCount(convSnapshot.data ?? const []);

        return Scaffold(
          appBar: AppBar(
            title: Text(titleText),
            actions: [
              if (widget.securityRepository != null)
                IconButton(
                  tooltip: 'Blocked Peers',
                  onPressed: _showBlockedPeersSheet,
                  icon: const Icon(Icons.block),
                ),
              if (_selectedTabIndex == 0)
                IconButton(
                  tooltip: 'Refresh nearby users',
                  onPressed: _refreshNearbyPeers,
                  icon: const Icon(Icons.refresh),
                ),
              if (_selectedTabIndex == 2 &&
                  widget.groupRepository != null &&
                  widget.groupMessageService != null)
                IconButton(
                  tooltip: 'New Group',
                  onPressed: _promptCreateGroup,
                  icon: const Icon(Icons.group_add_outlined),
                ),
            ],
          ),
          drawer: _buildNavigationDrawer(unreadCount: unreadCount),
          body: IndexedStack(
            index: _selectedTabIndex,
            children: [
              RefreshIndicator(
                onRefresh: _refreshNearbyPeers,
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.all(16),
                  children: [
                    _buildBleStatusCard(),
                    const SizedBox(height: 16),
                    _buildNearbySection(),
                  ],
                ),
              ),
              ConversationsView(
                conversationRepository: widget.conversationRepository,
                connectedPeerIds: _connectedPeerIds,
                isPeerConnected: _isConversationPeerConnected,
                onOpenConversation: _openConversation,
              ),
              _buildGroupsTabBody(),
            ],
          ),
          bottomNavigationBar: NavigationBar(
            selectedIndex: _selectedTabIndex,
            onDestinationSelected: (idx) {
              setState(() => _selectedTabIndex = idx);
            },
            destinations: [
              const NavigationDestination(
                icon: Icon(Icons.bluetooth_searching_outlined),
                selectedIcon: Icon(Icons.bluetooth_searching),
                label: 'Nearby',
              ),
              NavigationDestination(
                icon: Badge(
                  isLabelVisible: unreadCount > 0,
                  label: Text(unreadCount > 99 ? '99+' : '$unreadCount'),
                  child: const Icon(Icons.chat_bubble_outline),
                ),
                selectedIcon: Badge(
                  isLabelVisible: unreadCount > 0,
                  label: Text(unreadCount > 99 ? '99+' : '$unreadCount'),
                  child: const Icon(Icons.chat_bubble),
                ),
                label: 'Chats',
              ),
              const NavigationDestination(
                icon: Icon(Icons.groups_outlined),
                selectedIcon: Icon(Icons.groups),
                label: 'Groups',
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildGroupsTabBody() {
    if (widget.groupRepository == null || widget.groupMessageService == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'Group messaging is unavailable.',
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [_buildGroupsSection()],
    );
  }

  Widget _buildNavigationDrawer({int unreadCount = 0}) {
    final identity = widget.identityManager?.currentIdentity;
    final theme = Theme.of(context);

    return Drawer(
      child: ListView(
        padding: EdgeInsets.zero,
        children: [
          DrawerHeader(
            decoration: BoxDecoration(
              color: theme.colorScheme.primaryContainer,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Text(
                  'Offlink',
                  style: theme.textTheme.headlineSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: theme.colorScheme.onPrimaryContainer,
                  ),
                ),
                if (identity != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    identity.username,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onPrimaryContainer,
                    ),
                  ),
                ],
              ],
            ),
          ),
          ListTile(
            leading: const Icon(Icons.bluetooth_searching_outlined),
            title: const Text('Nearby'),
            selected: _selectedTabIndex == 0,
            onTap: () {
              Navigator.of(context).pop();
              setState(() => _selectedTabIndex = 0);
            },
          ),
          ListTile(
            leading: const Icon(Icons.chat_bubble_outline),
            title: const Text('Chats'),
            selected: _selectedTabIndex == 1,
            trailing: unreadCount > 0
                ? Badge(label: Text('$unreadCount'))
                : null,
            onTap: () {
              Navigator.of(context).pop();
              setState(() => _selectedTabIndex = 1);
            },
          ),
          ListTile(
            leading: const Icon(Icons.groups_outlined),
            title: const Text('Groups'),
            selected: _selectedTabIndex == 2,
            onTap: () {
              Navigator.of(context).pop();
              setState(() => _selectedTabIndex = 2);
            },
          ),
          const Divider(),
          ListTile(
            leading: const Icon(Icons.forum_outlined),
            title: const Text('Chat Logs'),
            onTap: () {
              Navigator.of(context).pop();
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ChatLogsPage(
                    messageRepository: widget.messageRepository,
                    conversationRepository: widget.conversationRepository,
                    groupRepository: widget.groupRepository,
                    identityManager: widget.identityManager,
                  ),
                ),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.terminal_outlined),
            title: const Text('App Logs'),
            onTap: () {
              Navigator.of(context).pop();
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      AppLogsPage(appLogService: widget.appLogService),
                ),
              );
            },
          ),
          ListTile(
            leading: const Icon(Icons.settings_outlined),
            title: const Text('Settings'),
            onTap: () {
              Navigator.of(context).pop();
              _openSettings();
            },
          ),
        ],
      ),
    );
  }

  Widget _buildBleStatusCard() {
    final theme = Theme.of(context);
    final connectedCount = _connectedPeerIds.length;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.bluetooth,
                  size: 20,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Text(
                  'Bluetooth Mesh',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: connectedCount > 0
                        ? Colors.green.withValues(alpha: 0.14)
                        : theme.colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text(
                    '$connectedCount connected',
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: connectedCount > 0
                          ? Colors.green.shade700
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                _buildStatusPill(
                  icon: Icons.bluetooth_searching,
                  label: 'Scanning',
                  enabled: _isScanning,
                ),
                _buildStatusPill(
                  icon: Icons.bluetooth_connected,
                  label: 'Advertising',
                  enabled: _isAdvertising,
                ),
              ],
            ),
            if (_errorMessage != null) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.error_outline,
                      size: 18,
                      color: theme.colorScheme.onErrorContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _errorMessage!,
                        style: TextStyle(
                          fontSize: 12,
                          color: theme.colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: _startBle,
                      child: const Text('Retry'),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildStatusPill({
    required IconData icon,
    required String label,
    required bool enabled,
  }) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: enabled
            ? theme.colorScheme.primaryContainer.withValues(alpha: 0.65)
            : theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: 16,
            color: enabled
                ? theme.colorScheme.primary
                : theme.colorScheme.outline,
          ),
          const SizedBox(width: 6),
          Text(
            label,
            style: theme.textTheme.labelMedium?.copyWith(
              color: enabled
                  ? theme.colorScheme.onPrimaryContainer
                  : theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(width: 6),
          Icon(
            enabled ? Icons.check_circle : Icons.pause_circle_outline,
            size: 14,
            color: enabled ? Colors.green : theme.colorScheme.outline,
          ),
        ],
      ),
    );
  }

  Widget _buildGroupsSection() {
    return StreamBuilder<List<Group>>(
      stream: widget.groupRepository!.watchAllGroups(),
      builder: (context, snapshot) {
        final groups = snapshot.data ?? [];

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Groups (${groups.length})',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                FilledButton.tonalIcon(
                  onPressed: _promptCreateGroup,
                  icon: const Icon(Icons.group_add, size: 18),
                  label: const Text('New Group'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (groups.isEmpty)
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Center(
                    child: Column(
                      children: [
                        Icon(
                          Icons.groups_outlined,
                          size: 40,
                          color: Theme.of(context).colorScheme.outline,
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          'No groups created yet.',
                          style: TextStyle(fontWeight: FontWeight.w500),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Create a group to chat with multiple nearby peers simultaneously.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: Theme.of(context).colorScheme.outline,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              ...groups.map((group) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Card(
                    child: ListTile(
                      leading: const CircleAvatar(child: Icon(Icons.groups)),
                      title: Text(group.name),
                      subtitle: Text('ID: ${group.id}'),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => _openGroupChat(group),
                    ),
                  ),
                );
              }),
          ],
        );
      },
    );
  }

  Widget _buildNearbySection() {
    final visiblePeers = _nearbyPeers
        .where((peer) => !_blockedPeerIds.contains(peer.peerId))
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'Nearby Offlink Users',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            if (visiblePeers.isNotEmpty)
              Text(
                '${visiblePeers.length} found',
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        if (visiblePeers.isEmpty)
          _buildEmptyNearbyState()
        else
          ...visiblePeers.map(_buildPeerTile),
      ],
    );
  }

  Widget _buildEmptyNearbyState() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            Icon(
              Icons.people_outline,
              size: 48,
              color: Theme.of(context).colorScheme.outline,
            ),
            const SizedBox(height: 12),
            const Text(
              'No nearby Offlink users found.',
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 6),
            Text(
              'Keep Bluetooth enabled and bring another Offlink device nearby.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPeerTile(BlePeer peer) {
    final theme = Theme.of(context);
    final isConnecting = _connectingPeerIds.contains(peer.peerId);
    final isConnected = _connectedPeerIds.contains(peer.peerId);
    final isReconnecting = _reconnectingPeerIds.contains(peer.peerId);

    final String titleText = peer.displayName.isNotEmpty
        ? peer.displayName
        : 'Offlink User';

    final String subtitleText;
    if (isConnected) {
      if (peer.deviceModel != null && peer.deviceModel!.isNotEmpty) {
        subtitleText = 'Connected • ${peer.deviceModel}';
      } else {
        subtitleText = 'Connected';
      }
    } else if (isReconnecting) {
      subtitleText = 'Reconnecting...';
    } else {
      final signalText = peer.signalStrength != null
          ? 'Signal: ${peer.signalStrength} dBm'
          : null;
      if (peer.deviceModel != null &&
          peer.deviceModel!.isNotEmpty &&
          peer.deviceModel!.toLowerCase() != titleText.toLowerCase()) {
        subtitleText = signalText != null
            ? '${peer.deviceModel} • $signalText'
            : peer.deviceModel!;
      } else {
        subtitleText = signalText ?? 'Nearby';
      }
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Card(
        child: ListTile(
          minVerticalPadding: 10,
          onTap: isConnected && widget.messageService != null
              ? () => _openChat(peer)
              : null,
          leading: Stack(
            clipBehavior: Clip.none,
            children: [
              CircleAvatar(
                backgroundColor: isConnected
                    ? theme.colorScheme.primaryContainer
                    : theme.colorScheme.surfaceContainerHighest,
                child: Icon(
                  isConnected ? Icons.bluetooth_connected : Icons.person,
                  color: isConnected
                      ? theme.colorScheme.onPrimaryContainer
                      : theme.colorScheme.onSurfaceVariant,
                ),
              ),
              if (isConnected || isReconnecting)
                Positioned(
                  right: -1,
                  bottom: -1,
                  child: Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(
                      color: isConnected ? Colors.green : Colors.orange,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: theme.colorScheme.surface,
                        width: 2,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          title: Text(
            titleText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          subtitle: Text(
            subtitleText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: isConnecting
              ? const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : isConnected
              ? Wrap(
                  spacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (widget.messageService != null)
                      FilledButton.icon(
                        onPressed: () => _openChat(peer),
                        icon: const Icon(Icons.chat_outlined, size: 16),
                        label: const Text('Chat'),
                      ),
                    OutlinedButton(
                      onPressed: () => _disconnectFromPeer(peer),
                      child: const Text('Disconnect'),
                    ),
                    PopupMenuButton<String>(
                      tooltip: 'More peer actions',
                      onSelected: (value) {
                        if (value == 'ping') {
                          _sendTestPacket(peer);
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem<String>(
                          value: 'ping',
                          child: Text('Send Ping'),
                        ),
                      ],
                    ),
                  ],
                )
              : FilledButton(
                  onPressed: () => _connectToPeer(peer),
                  child: const Text('Connect'),
                ),
        ),
      ),
    );
  }
}
