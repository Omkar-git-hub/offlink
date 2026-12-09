// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import '../../crypto/session/encrypted_payload.dart';
import '../../crypto/session/handshake_payload.dart';
import '../../crypto/session/secure_session_service.dart';
import '../identity/identity_manager.dart';
import '../identity/peer_address_book.dart';
import '../protocol/connection_payload.dart';
import '../protocol/offlink_message_type.dart';
import '../protocol/offlink_packet.dart';
import '../protocol/packet_transport.dart';
import '../security/peer_security_repository.dart';
import '../security/safety_fingerprint_generator.dart';
import '../security/trust_status.dart';
import 'chat_message.dart';
import 'conversation.dart';
import 'conversation_repository.dart';
import 'message_repository.dart';
import 'message_service.dart';

class DirectMessageService implements MessageService {
  DirectMessageService({
    required PacketTransport packetTransport,
    required IdentityManager identityManager,
    MessageRepository? messageRepository,
    ConversationRepository? conversationRepository,
    SecureSessionService? secureSessionService,
    PeerSecurityRepository? peerSecurityRepository,
    PeerAddressBook? peerAddressBook,
    this.onPendingMessageQueued,
  }) : _packetTransport = packetTransport,
       _identityManager = identityManager,
       _messageRepository = messageRepository,
       _conversationRepository = conversationRepository,
       _secureSessionService = secureSessionService,
       _peerSecurityRepository = peerSecurityRepository,
       _peerAddressBook = peerAddressBook {
    _subscription = _packetTransport.incomingPackets.listen(
      _handleIncomingPacket,
    );
  }

  final PacketTransport _packetTransport;
  final IdentityManager _identityManager;
  final MessageRepository? _messageRepository;
  final ConversationRepository? _conversationRepository;
  final SecureSessionService? _secureSessionService;
  final PeerSecurityRepository? _peerSecurityRepository;
  final PeerAddressBook? _peerAddressBook;

  /// Optional callback invoked after an outgoing message fails immediate
  /// transport and remains persisted in the pending queue for retry.
  void Function()? onPendingMessageQueued;

  PeerSecurityRepository? get peerSecurityRepository => _peerSecurityRepository;
  IdentityManager get identityManager => _identityManager;
  SecureSessionService? get secureSessionService => _secureSessionService;
  PeerAddressBook? get peerAddressBook => _peerAddressBook;

  final StreamController<ChatMessage> _incomingMessagesController =
      StreamController<ChatMessage>.broadcast();

  final StreamController<({String peerId, String username})>
  _peerIdentityUpdatesController =
      StreamController<({String peerId, String username})>.broadcast();

  final StreamController<ConnectionRequestPayload>
  _incomingConnectionRequestsController =
      StreamController<ConnectionRequestPayload>.broadcast();

  final StreamController<ConnectionResponsePayload>
  _incomingConnectionResponsesController =
      StreamController<ConnectionResponsePayload>.broadcast();

  final Map<String, Completer<ConnectionResponsePayload>>
  _pendingConnectionRequests = {};

  StreamSubscription<OfflinkPacket>? _subscription;

  @override
  Stream<ChatMessage> get incomingMessages =>
      _incomingMessagesController.stream;

  Stream<({String peerId, String username})> get peerIdentityUpdates =>
      _peerIdentityUpdatesController.stream;

  Stream<ConnectionRequestPayload> get incomingConnectionRequests =>
      _incomingConnectionRequestsController.stream;

  Stream<ConnectionResponsePayload> get incomingConnectionResponses =>
      _incomingConnectionResponsesController.stream;

  bool hasSecureSession(String peerNodeId) {
    return _secureSessionService?.hasSession(peerNodeId) ?? false;
  }

  Future<ConnectionResponsePayload> sendConnectionRequest({
    required String peerId,
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final localIdentity = _identityManager.currentIdentity;
    if (localIdentity == null) {
      throw StateError(
        'Cannot send connection request: No local identity found.',
      );
    }

    final keyPair = await _identityManager.keyService.loadPrivateKey();
    if (keyPair == null) {
      throw StateError(
        'Cannot send connection request: Local private key missing.',
      );
    }

    final publicKey = await keyPair.extractPublicKey();
    final publicKeyHex = publicKey.bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();

    final requestId = 'conn-req-${DateTime.now().microsecondsSinceEpoch}';
    final now = DateTime.now().toUtc();

    final requestPayload = ConnectionRequestPayload(
      requestId: requestId,
      senderNodeId: localIdentity.nodeId,
      senderUsername: localIdentity.username,
      senderIdentityPublicKey: publicKeyHex,
      timestamp: now,
    );

    final packet = OfflinkPacket(
      messageId: requestId,
      senderNodeId: localIdentity.nodeId,
      recipientNodeId: peerId,
      messageType: OfflinkMessageType.connectionRequest,
      timestamp: now,
      ttl: 1,
      payload: requestPayload.encode(),
    );

    final completer = Completer<ConnectionResponsePayload>();
    _pendingConnectionRequests[requestId] = completer;

    try {
      await _packetTransport.sendPacket(peerId: peerId, packet: packet);
      final response = await completer.future.timeout(
        timeout,
        onTimeout: () {
          _pendingConnectionRequests.remove(requestId);
          throw TimeoutException(
            'Connection request timed out waiting for peer response.',
          );
        },
      );

      if (response.accepted) {
        _peerAddressBook?.registerPeer(
          peerId: peerId,
          nodeId: response.responderNodeId,
          username: response.responderUsername,
          publicKey: response.responderIdentityPublicKey,
        );

        await _recordPeerTrust(
          response.responderNodeId,
          response.responderIdentityPublicKey,
        );

        await _updatePeerDisplayName(
          response.responderNodeId,
          response.responderUsername,
        );

        final sessionService = _secureSessionService;
        if (sessionService != null &&
            !sessionService.hasSession(response.responderNodeId)) {
          await initiateSecureSession(
            peerId: peerId,
            recipientNodeId: response.responderNodeId,
          );
        }
      }

      return response;
    } finally {
      _pendingConnectionRequests.remove(requestId);
    }
  }

  Future<void> respondToConnectionRequest({
    required ConnectionRequestPayload request,
    required String peerId,
    required bool accept,
    String? reason,
  }) async {
    final localIdentity = _identityManager.currentIdentity;
    if (localIdentity == null) {
      throw StateError(
        'Cannot respond to connection request: No local identity found.',
      );
    }

    final keyPair = await _identityManager.keyService.loadPrivateKey();
    if (keyPair == null) {
      throw StateError(
        'Cannot respond to connection request: Local private key missing.',
      );
    }

    final publicKey = await keyPair.extractPublicKey();
    final publicKeyHex = publicKey.bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();

    final now = DateTime.now().toUtc();
    final responsePayload = ConnectionResponsePayload(
      requestId: request.requestId,
      responderNodeId: localIdentity.nodeId,
      responderUsername: localIdentity.username,
      responderIdentityPublicKey: publicKeyHex,
      accepted: accept,
      reason: reason,
      timestamp: now,
    );

    final packet = OfflinkPacket(
      messageId: 'conn-resp-${DateTime.now().microsecondsSinceEpoch}',
      senderNodeId: localIdentity.nodeId,
      recipientNodeId: request.senderNodeId,
      messageType: OfflinkMessageType.connectionResponse,
      timestamp: now,
      ttl: 1,
      payload: responsePayload.encode(),
    );

    if (accept) {
      _peerAddressBook?.registerPeer(
        peerId: peerId,
        nodeId: request.senderNodeId,
        username: request.senderUsername,
        publicKey: request.senderIdentityPublicKey,
      );

      await _recordPeerTrust(
        request.senderNodeId,
        request.senderIdentityPublicKey,
      );

      await _updatePeerDisplayName(
        request.senderNodeId,
        request.senderUsername,
      );
    }

    await _packetTransport.sendPacket(peerId: peerId, packet: packet);
  }

  Future<void> initiateSecureSession({
    required String peerId,
    required String recipientNodeId,
  }) async {
    if (_secureSessionService == null) {
      return;
    }

    final localNodeId =
        _identityManager.currentIdentity?.nodeId ?? 'local-node';
    final localUsername = _identityManager.currentIdentity?.username;
    final handshakeInit = await _secureSessionService.createHandshakeInit(
      recipientNodeId,
      senderUsername: localUsername,
    );

    final packet = OfflinkPacket(
      messageId: 'handshake-init-${DateTime.now().microsecondsSinceEpoch}',
      senderNodeId: localNodeId,
      recipientNodeId: recipientNodeId,
      messageType: OfflinkMessageType.handshakeInit,
      timestamp: DateTime.now().toUtc(),
      ttl: 3,
      payload: handshakeInit.encode(),
    );

    await _packetTransport.sendPacket(peerId: peerId, packet: packet);
  }

  Future<void> _handleIncomingPacket(OfflinkPacket packet) async {
    // Security check: Drop all packets from locally blocked peers.
    if (_peerSecurityRepository != null) {
      if (await _peerSecurityRepository.isPeerBlocked(packet.senderNodeId)) {
        return;
      }
    }

    // Ignore group and location packets; handled by their respective services
    if (packet.messageType == OfflinkMessageType.groupMessage ||
        packet.messageType == OfflinkMessageType.groupMembership ||
        packet.messageType == OfflinkMessageType.location) {
      return;
    }

    if (packet.messageType == OfflinkMessageType.connectionRequest) {
      try {
        final req = ConnectionRequestPayload.decode(packet.payload);
        _peerAddressBook?.registerPeer(
          peerId: packet.senderNodeId,
          nodeId: req.senderNodeId,
          username: req.senderUsername,
          publicKey: req.senderIdentityPublicKey,
        );
        _incomingConnectionRequestsController.add(req);
      } catch (_) {}
      return;
    }

    if (packet.messageType == OfflinkMessageType.connectionResponse) {
      try {
        final resp = ConnectionResponsePayload.decode(packet.payload);
        final completer = _pendingConnectionRequests[resp.requestId];
        if (completer != null && !completer.isCompleted) {
          completer.complete(resp);
        }
        _incomingConnectionResponsesController.add(resp);
      } catch (_) {}
      return;
    }

    if (packet.messageType == OfflinkMessageType.handshakeInit) {
      try {
        final initPayload = HandshakeInitPayload.decode(packet.payload);

        await _recordPeerTrust(
          initPayload.senderNodeId,
          initPayload.senderIdentityPublicKey,
        );

        if (initPayload.senderUsername != null &&
            initPayload.senderUsername!.trim().isNotEmpty) {
          await _updatePeerDisplayName(
            initPayload.senderNodeId,
            initPayload.senderUsername!.trim(),
          );
        }

        if (_secureSessionService == null) {
          return;
        }

        // If peer trust is mismatched (MITM detected), reject handshake response
        if (_peerSecurityRepository != null) {
          final trust = await _peerSecurityRepository.getPeerTrust(
            initPayload.senderNodeId,
          );
          if (trust != null && trust.isMismatched) {
            return;
          }
        }

        final localUsername = _identityManager.currentIdentity?.username;
        final responsePayload = await _secureSessionService.handleHandshakeInit(
          initPayload,
          senderUsername: localUsername,
        );

        final localNodeId =
            _identityManager.currentIdentity?.nodeId ?? 'local-node';
        final responsePacket = OfflinkPacket(
          messageId: 'handshake-resp-${DateTime.now().microsecondsSinceEpoch}',
          senderNodeId: localNodeId,
          recipientNodeId: packet.senderNodeId,
          messageType: OfflinkMessageType.handshakeResponse,
          timestamp: DateTime.now().toUtc(),
          ttl: 3,
          payload: responsePayload.encode(),
        );

        await _packetTransport.sendPacket(
          peerId: packet.senderNodeId,
          packet: responsePacket,
        );
      } catch (_) {
        return;
      }
      return;
    }

    if (packet.messageType == OfflinkMessageType.handshakeResponse) {
      try {
        final responsePayload = HandshakeResponsePayload.decode(packet.payload);

        await _recordPeerTrust(
          responsePayload.senderNodeId,
          responsePayload.senderIdentityPublicKey,
        );

        if (responsePayload.senderUsername != null &&
            responsePayload.senderUsername!.trim().isNotEmpty) {
          await _updatePeerDisplayName(
            responsePayload.senderNodeId,
            responsePayload.senderUsername!.trim(),
          );
        }

        if (_secureSessionService == null) {
          return;
        }

        if (_peerSecurityRepository != null) {
          final trust = await _peerSecurityRepository.getPeerTrust(
            responsePayload.senderNodeId,
          );
          if (trust != null && trust.isMismatched) {
            return;
          }
        }

        await _secureSessionService.handleHandshakeResponse(responsePayload);
      } catch (_) {
        return;
      }
      return;
    }

    if (packet.messageType == OfflinkMessageType.acknowledgement) {
      final ackMessageId = packet.payload;
      if (_messageRepository != null) {
        await _messageRepository.updateMessageStatus(
          ackMessageId,
          ChatMessageStatus.delivered,
        );
        final updated = await _messageRepository.getMessageById(ackMessageId);
        if (updated != null) {
          _incomingMessagesController.add(updated);
        }
      }
      return;
    }

    String messageContent;

    if (packet.messageType == OfflinkMessageType.encrypted) {
      if (_secureSessionService == null) {
        return;
      }
      try {
        final encryptedPayload = EncryptedPayload.decode(packet.payload);
        messageContent = await _secureSessionService.decrypt(
          peerNodeId: packet.senderNodeId,
          encryptedPayload: encryptedPayload,
          messageId: packet.messageId,
          senderNodeId: packet.senderNodeId,
          recipientNodeId: packet.recipientNodeId,
        );
      } catch (_) {
        // Discard packet on authentication failure or replay attack without leaking plaintext
        return;
      }
    } else if (packet.messageType == OfflinkMessageType.text) {
      messageContent = packet.payload;
    } else {
      return;
    }

    final localNodeId =
        _identityManager.currentIdentity?.nodeId ?? 'local-node';
    final ackPacket = OfflinkPacket(
      messageId: 'ack-${DateTime.now().microsecondsSinceEpoch}',
      senderNodeId: localNodeId,
      recipientNodeId: packet.senderNodeId,
      messageType: OfflinkMessageType.acknowledgement,
      timestamp: DateTime.now().toUtc(),
      ttl: 4,
      payload: packet.messageId,
    );

    // Idempotent deduplication check:
    // If this message was already received and persisted, still send the delivery ACK back
    // so the sender knows it was received, but do NOT increment unreadCount or emit duplicate UI events.
    if (_messageRepository != null) {
      final existing = await _messageRepository.getMessageById(
        packet.messageId,
      );
      if (existing != null) {
        try {
          await _packetTransport.sendPacket(
            peerId: packet.senderNodeId,
            packet: ackPacket,
          );
        } catch (_) {}
        return;
      }
    }

    final message = ChatMessage(
      id: packet.messageId,
      conversationId: packet.senderNodeId,
      senderNodeId: packet.senderNodeId,
      recipientNodeId: packet.recipientNodeId,
      content: messageContent,
      timestamp: packet.timestamp,
      isOutgoing: false,
      status: ChatMessageStatus.delivered,
    );

    if (_conversationRepository != null) {
      final existing = await _conversationRepository.getConversationByPeer(
        packet.senderNodeId,
      );
      final conversation = Conversation(
        id: existing?.id ?? packet.senderNodeId,
        peerNodeId: packet.senderNodeId,
        peerDisplayName:
            existing?.peerDisplayName ??
            'Peer ${packet.senderNodeId.length > 8 ? packet.senderNodeId.substring(0, 8) : packet.senderNodeId}',
        lastMessage: messageContent,
        unreadCount: (existing?.unreadCount ?? 0) + 1,
        updatedAt: packet.timestamp,
      );
      await _conversationRepository.upsertConversation(conversation);
    }

    if (_messageRepository != null) {
      await _messageRepository.saveMessage(
        message,
        conversationId: packet.senderNodeId,
      );
    }

    _incomingMessagesController.add(message);

    try {
      await _packetTransport.sendPacket(
        peerId: packet.senderNodeId,
        packet: ackPacket,
      );
    } catch (_) {
      // Best-effort mesh delivery confirmation
    }
  }

  @override
  Future<ChatMessage> sendMessage({
    required String peerId,
    required String recipientNodeId,
    required String content,
  }) async {
    final trimmedContent = content.trim();
    if (trimmedContent.isEmpty) {
      throw ArgumentError('Message content cannot be empty.');
    }

    if (_peerSecurityRepository != null) {
      if (await _peerSecurityRepository.isPeerBlocked(recipientNodeId)) {
        throw StateError(
          'Cannot send message to blocked peer $recipientNodeId.',
        );
      }
    }

    final localNodeId =
        _identityManager.currentIdentity?.nodeId ?? 'local-node';
    final messageId = 'msg-${DateTime.now().microsecondsSinceEpoch}';
    final now = DateTime.now().toUtc();

    OfflinkPacket packet;
    if (_secureSessionService != null &&
        _secureSessionService.hasSession(recipientNodeId)) {
      final encryptedPayload = await _secureSessionService.encrypt(
        peerNodeId: recipientNodeId,
        plaintext: trimmedContent,
        messageId: messageId,
        senderNodeId: localNodeId,
        recipientNodeId: recipientNodeId,
      );

      packet = OfflinkPacket(
        messageId: messageId,
        senderNodeId: localNodeId,
        recipientNodeId: recipientNodeId,
        messageType: OfflinkMessageType.encrypted,
        timestamp: now,
        ttl: 3,
        payload: encryptedPayload.encode(),
      );
    } else {
      packet = OfflinkPacket(
        messageId: messageId,
        senderNodeId: localNodeId,
        recipientNodeId: recipientNodeId,
        messageType: OfflinkMessageType.text,
        timestamp: now,
        ttl: 3,
        payload: trimmedContent,
      );
    }

    final message = ChatMessage(
      id: messageId,
      conversationId: recipientNodeId,
      senderNodeId: localNodeId,
      recipientNodeId: recipientNodeId,
      content: trimmedContent,
      timestamp: now,
      isOutgoing: true,
      status: ChatMessageStatus.sent,
    );

    if (_conversationRepository != null) {
      final existing = await _conversationRepository.getConversationByPeer(
        recipientNodeId,
      );
      final conversation = Conversation(
        id: existing?.id ?? recipientNodeId,
        peerNodeId: recipientNodeId,
        peerDisplayName:
            existing?.peerDisplayName ??
            'Peer ${recipientNodeId.length > 8 ? recipientNodeId.substring(0, 8) : recipientNodeId}',
        lastMessage: trimmedContent,
        unreadCount: existing?.unreadCount ?? 0,
        updatedAt: now,
      );
      await _conversationRepository.upsertConversation(conversation);
    }

    if (_messageRepository != null) {
      await _messageRepository.saveMessage(
        message,
        conversationId: recipientNodeId,
      );
    }

    try {
      await _packetTransport.sendPacket(peerId: peerId, packet: packet);
    } catch (_) {
      // Saved in offline message queue; recovery service will retry when connected
    } finally {
      // Wake recovery service so ACK timeouts and transport failures are retried
      // even when MeshPacketRouter handles offline queuing without throwing.
      onPendingMessageQueued?.call();
    }

    return message;
  }

  Future<void> retryMessage({
    required ChatMessage message,
    String? peerId,
  }) async {
    final targetPeer = peerId ?? message.recipientNodeId;
    final now = DateTime.now().toUtc();

    OfflinkPacket packet;
    if (_secureSessionService != null &&
        _secureSessionService.hasSession(message.recipientNodeId)) {
      final encryptedPayload = await _secureSessionService.encrypt(
        peerNodeId: message.recipientNodeId,
        plaintext: message.content,
        messageId: message.id,
        senderNodeId: message.senderNodeId,
        recipientNodeId: message.recipientNodeId,
      );

      packet = OfflinkPacket(
        messageId: message.id,
        senderNodeId: message.senderNodeId,
        recipientNodeId: message.recipientNodeId,
        messageType: OfflinkMessageType.encrypted,
        timestamp: now,
        ttl: 4,
        payload: encryptedPayload.encode(),
      );
    } else {
      packet = OfflinkPacket(
        messageId: message.id,
        senderNodeId: message.senderNodeId,
        recipientNodeId: message.recipientNodeId,
        messageType: OfflinkMessageType.text,
        timestamp: now,
        ttl: 4,
        payload: message.content,
      );
    }

    await _packetTransport.sendPacket(peerId: targetPeer, packet: packet);
  }

  Future<void> _recordPeerTrust(
    String peerNodeId,
    String peerPublicKeyHex,
  ) async {
    if (_peerSecurityRepository == null) return;
    try {
      final localPublicKey = _identityManager.currentIdentity?.publicKey ?? '';
      if (localPublicKey.isEmpty || peerPublicKeyHex.isEmpty) return;

      final generator = const SafetyFingerprintGenerator();
      final fingerprint = await generator.generateNumericFingerprint(
        localPublicKeyHex: localPublicKey,
        peerPublicKeyHex: peerPublicKeyHex,
      );

      final existing = await _peerSecurityRepository.getPeerTrust(peerNodeId);
      final now = DateTime.now().toUtc();

      if (existing != null) {
        if (existing.peerPublicKey.toLowerCase() !=
            peerPublicKeyHex.toLowerCase()) {
          // KEY MISMATCH! Active MITM or identity re-key detected!
          await _peerSecurityRepository.saveOrUpdatePeerTrust(
            existing.copyWith(
              peerPublicKey: peerPublicKeyHex,
              safetyFingerprint: fingerprint,
              trustStatus: TrustStatus.mismatched,
              updatedAt: now,
            ),
          );
        } else {
          // Key unchanged; preserve verification status
          await _peerSecurityRepository.saveOrUpdatePeerTrust(
            existing.copyWith(updatedAt: now),
          );
        }
      } else {
        await _peerSecurityRepository.saveOrUpdatePeerTrust(
          PeerTrust(
            peerNodeId: peerNodeId,
            peerPublicKey: peerPublicKeyHex,
            safetyFingerprint: fingerprint,
            trustStatus: TrustStatus.unverified,
            updatedAt: now,
          ),
        );
      }
    } catch (_) {
      // Do not fail handshake if trust recording encounters an issue
    }
  }

  Future<void> _updatePeerDisplayName(
    String peerNodeId,
    String username,
  ) async {
    if (_conversationRepository != null) {
      final existing = await _conversationRepository.getConversationByPeer(
        peerNodeId,
      );
      final conversation = Conversation(
        id: existing?.id ?? peerNodeId,
        peerNodeId: peerNodeId,
        peerDisplayName: username,
        lastMessage: existing?.lastMessage,
        unreadCount: existing?.unreadCount ?? 0,
        updatedAt: existing?.updatedAt ?? DateTime.now().toUtc(),
      );
      await _conversationRepository.upsertConversation(conversation);
    }
    _peerIdentityUpdatesController.add((
      peerId: peerNodeId,
      username: username,
    ));
  }

  @override
  void dispose() {
    _subscription?.cancel();
    _subscription = null;
    _incomingMessagesController.close();
    _peerIdentityUpdatesController.close();
    _incomingConnectionRequestsController.close();
    _incomingConnectionResponsesController.close();
    for (final completer in _pendingConnectionRequests.values) {
      if (!completer.isCompleted) {
        completer.completeError(
          StateError('DirectMessageService was disposed.'),
        );
      }
    }
    _pendingConnectionRequests.clear();
  }
}
