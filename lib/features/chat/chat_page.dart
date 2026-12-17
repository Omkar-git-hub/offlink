import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../bluetooth/ble_models.dart';
import '../../domain/location/live_location_session.dart';
import '../../domain/location/location_payload.dart';
import '../../domain/location/location_service.dart';
import '../../domain/messaging/chat_message.dart';
import '../../domain/messaging/direct_message_service.dart';
import '../../domain/messaging/message_repository.dart';
import '../../domain/messaging/message_service.dart';
import '../../domain/security/peer_security_repository.dart';
import '../../domain/security/trust_status.dart';
import '../location/location_bubble.dart';
import '../location/location_sharing_sheet.dart';
import 'safety_fingerprint_dialog.dart';

class ChatPage extends StatefulWidget {
  const ChatPage({
    super.key,
    required this.peer,
    required this.messageService,
    this.messageRepository,
    this.locationService,
    this.securityRepository,
    this.isConnected = true,
    this.connectionStateStream,
  });

  final BlePeer peer;
  final MessageService messageService;
  final MessageRepository? messageRepository;
  final LocationService? locationService;
  final PeerSecurityRepository? securityRepository;
  final bool isConnected;
  final Stream<bool>? connectionStateStream;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  final TextEditingController _textController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  final List<ChatMessage> _messages = [];

  StreamSubscription<ChatMessage>? _messageSubscription;
  StreamSubscription<ChatMessage>? _locationSubscription;
  StreamSubscription<List<LiveLocationSession>>? _activeSessionsSubscription;
  StreamSubscription<bool>? _connectionSubscription;
  bool _isSending = false;
  bool _isPeerBlocked = false;
  late bool _isConnected;
  PeerTrust? _peerTrust;

  PeerSecurityRepository? get _effectiveSecurityRepository {
    if (widget.securityRepository != null) return widget.securityRepository;
    if (widget.messageService is DirectMessageService) {
      return (widget.messageService as DirectMessageService)
          .peerSecurityRepository;
    }
    return null;
  }

  String get _targetNodeId {
    if (widget.peer.nodeId != null && widget.peer.nodeId!.isNotEmpty) {
      return widget.peer.nodeId!;
    }
    if (widget.messageService is DirectMessageService) {
      final book =
          (widget.messageService as DirectMessageService).peerAddressBook;
      final mapped = book?.getNodeId(widget.peer.peerId);
      if (mapped != null && mapped.isNotEmpty) return mapped;
    }
    return widget.peer.peerId;
  }

  bool _matchesPeer(String id) {
    if (id == widget.peer.peerId) return true;
    if (widget.peer.nodeId != null && id == widget.peer.nodeId) return true;
    if (widget.messageService is DirectMessageService) {
      final book =
          (widget.messageService as DirectMessageService).peerAddressBook;
      if (book != null) {
        final mappedNodeId = book.getNodeId(widget.peer.peerId);
        if (mappedNodeId != null && id == mappedNodeId) return true;
        final mappedPeerId = book.getPeerId(id);
        if (mappedPeerId != null && mappedPeerId == widget.peer.peerId) {
          return true;
        }
      }
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    _isConnected = widget.isConnected;

    _connectionSubscription = widget.connectionStateStream?.listen((connected) {
      if (!mounted) return;
      setState(() => _isConnected = connected);
    });

    _messageSubscription = widget.messageService.incomingMessages.listen(
      _handleIncomingMessage,
    );

    if (widget.locationService != null) {
      _locationSubscription = widget.locationService!.locationMessages.listen(
        _handleLocationMessage,
      );
      _activeSessionsSubscription = widget.locationService!.activeSessionsStream
          .listen((_) {
            if (mounted) setState(() {});
          });
    }

    if (widget.messageRepository != null) {
      _loadPersistedHistory();
    }

    _loadSecurityStatus();

    if (widget.messageService is DirectMessageService && widget.isConnected) {
      final directService = widget.messageService as DirectMessageService;
      final target = _targetNodeId;
      if (!directService.hasSecureSession(target)) {
        directService.initiateSecureSession(
          peerId: widget.peer.peerId,
          recipientNodeId: target,
        );
      }
    }
  }

  Future<void> _loadSecurityStatus() async {
    final repo = _effectiveSecurityRepository;
    if (repo == null) return;
    final target = _targetNodeId;
    final blocked =
        await repo.isPeerBlocked(target) ||
        await repo.isPeerBlocked(widget.peer.peerId);
    final trust =
        await repo.getPeerTrust(target) ??
        await repo.getPeerTrust(widget.peer.peerId);
    if (mounted) {
      setState(() {
        _isPeerBlocked = blocked;
        _peerTrust = trust;
      });
    }
  }

  Future<void> _toggleBlockPeer() async {
    final repo = _effectiveSecurityRepository;
    if (repo == null) return;

    if (_isPeerBlocked) {
      await repo.unblockPeer(widget.peer.peerId);
      if (mounted) {
        setState(() => _isPeerBlocked = false);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${widget.peer.displayName} unblocked.')),
        );
      }
    } else {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('Block ${widget.peer.displayName}?'),
          content: const Text(
            'You will no longer receive messages or connection requests from this peer, and packets from them will be discarded.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              style: FilledButton.styleFrom(backgroundColor: Colors.red),
              child: const Text('Block'),
            ),
          ],
        ),
      );

      if (confirmed == true) {
        await repo.blockPeer(widget.peer.peerId);
        if (mounted) {
          setState(() => _isPeerBlocked = true);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('${widget.peer.displayName} blocked.')),
          );
        }
      }
    }
  }

  Future<void> _openSafetyDialog() async {
    final repo = _effectiveSecurityRepository;
    if (repo == null) return;

    String localKey = '';
    String peerKey = _peerTrust?.peerPublicKey ?? '';

    if (widget.messageService is DirectMessageService) {
      final direct = widget.messageService as DirectMessageService;
      localKey = direct.identityManager.currentIdentity?.publicKey ?? '';
      final session = direct.secureSessionService?.getSession(
        widget.peer.peerId,
      );
      if (session != null) {
        peerKey = session.peerIdentityPublicKey;
      }
    }

    if (peerKey.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Establish an encrypted session first to verify safety fingerprint.',
          ),
        ),
      );
      return;
    }

    await showDialog<void>(
      context: context,
      builder: (ctx) => SafetyFingerprintDialog(
        peerNodeId: widget.peer.peerId,
        peerDisplayName: widget.peer.displayName,
        localPublicKeyHex: localKey,
        peerPublicKeyHex: peerKey,
        securityRepository: repo,
        initialTrust: _peerTrust,
      ),
    );

    _loadSecurityStatus();
  }

  Future<void> _loadPersistedHistory() async {
    try {
      final target = _targetNodeId;
      final history1 = await widget.messageRepository!
          .getMessagesForConversation(widget.peer.peerId);
      final history2 = target != widget.peer.peerId
          ? await widget.messageRepository!.getMessagesForConversation(target)
          : <ChatMessage>[];

      if (!mounted) return;
      setState(() {
        for (final msg in [...history1, ...history2]) {
          if (!_messages.any((m) => m.id == msg.id)) {
            _messages.add(msg);
          }
        }
        _messages.sort((a, b) => a.timestamp.compareTo(b.timestamp));
      });
      _scrollToBottom();
    } catch (_) {
      // Gracefully handle persistence retrieval errors
    }
  }

  void _handleIncomingMessage(ChatMessage message) {
    if (_matchesPeer(message.senderNodeId) ||
        _matchesPeer(message.recipientNodeId) ||
        _matchesPeer(message.conversationId)) {
      setState(() {
        final existingIndex = _messages.indexWhere((m) => m.id == message.id);
        if (existingIndex >= 0) {
          _messages[existingIndex] = message;
        } else {
          _messages.add(message);
        }
        _messages.sort((a, b) => a.timestamp.compareTo(b.timestamp));
      });
      _scrollToBottom();
    }
  }

  void _handleLocationMessage(ChatMessage message) {
    if (_matchesPeer(message.conversationId) ||
        _matchesPeer(message.senderNodeId) ||
        _matchesPeer(message.recipientNodeId)) {
      setState(() {
        final existingIndex = _messages.indexWhere((m) => m.id == message.id);
        if (existingIndex >= 0) {
          _messages[existingIndex] = message;
        } else {
          _messages.add(message);
        }
        _messages.sort((a, b) => a.timestamp.compareTo(b.timestamp));
      });
      _scrollToBottom();
    }
  }

  Future<void> _sendMessage() async {
    if (_isSending || _isPeerBlocked) {
      return;
    }

    final text = _textController.text.trim();
    if (text.isEmpty) {
      return;
    }

    setState(() {
      _isSending = true;
    });

    _textController.clear();

    try {
      final target = _targetNodeId;
      final message = await widget.messageService.sendMessage(
        peerId: widget.peer.peerId,
        recipientNodeId: target,
        content: text,
      );

      if (!mounted) {
        return;
      }

      setState(() {
        if (!_messages.any((m) => m.id == message.id)) {
          _messages.add(message);
        }
      });
      _scrollToBottom();
    } catch (error) {
      if (!mounted) {
        return;
      }

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Failed to send message: $error'),
          backgroundColor: Theme.of(context).colorScheme.error,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isSending = false;
        });
      }
    }
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  @override
  void dispose() {
    _connectionSubscription?.cancel();
    _messageSubscription?.cancel();
    _locationSubscription?.cancel();
    _activeSessionsSubscription?.cancel();
    _textController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isEncrypted =
        widget.messageService is DirectMessageService &&
        (widget.messageService as DirectMessageService).hasSecureSession(
          widget.peer.peerId,
        );

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    widget.peer.displayName.isNotEmpty
                        ? widget.peer.displayName
                        : 'Offlink User',
                    style: const TextStyle(fontSize: 18),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (_peerTrust?.isVerified == true) ...[
                  const SizedBox(width: 6),
                  const Icon(Icons.verified, size: 16, color: Colors.green),
                ],
              ],
            ),
            Row(
              children: [
                Icon(
                  Icons.circle,
                  size: 10,
                  color: _isConnected ? Colors.green : Colors.grey,
                ),
                const SizedBox(width: 6),
                Text(
                  _isConnected ? 'Connected' : 'Offline',
                  style: TextStyle(
                    fontSize: 12,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                if (isEncrypted) ...[
                  const SizedBox(width: 8),
                  const Icon(Icons.lock, size: 12, color: Colors.green),
                  const SizedBox(width: 4),
                  Text(
                    'Encrypted',
                    style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
        actions: [
          PopupMenuButton<String>(
            tooltip: 'Security & Options',
            icon: const Icon(Icons.shield_outlined),
            onSelected: (value) {
              if (value == 'safety') {
                _openSafetyDialog();
              } else if (value == 'block') {
                _toggleBlockPeer();
              }
            },
            itemBuilder: (ctx) => [
              const PopupMenuItem(
                value: 'safety',
                child: Row(
                  children: [
                    Icon(Icons.fingerprint, size: 20),
                    SizedBox(width: 8),
                    Expanded(child: Text('Safety Fingerprint')),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'block',
                child: Row(
                  children: [
                    Icon(
                      _isPeerBlocked ? Icons.lock_open : Icons.block,
                      color: _isPeerBlocked ? Colors.green : Colors.red,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _isPeerBlocked ? 'Unblock Peer' : 'Block Peer',
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_isPeerBlocked)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                color: theme.colorScheme.errorContainer,
                child: Row(
                  children: [
                    Icon(
                      Icons.block,
                      color: theme.colorScheme.onErrorContainer,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'You have blocked this peer. Incoming and outgoing packets are disabled.',
                        style: TextStyle(
                          color: theme.colorScheme.onErrorContainer,
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (_peerTrust?.isMismatched == true)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                color: theme.colorScheme.tertiaryContainer,
                child: Row(
                  children: [
                    Icon(
                      Icons.warning_amber_rounded,
                      color: theme.colorScheme.onTertiaryContainer,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Security Alert: Peer identity key has changed! Verify fingerprint before communicating.',
                        style: TextStyle(
                          color: theme.colorScheme.onTertiaryContainer,
                          fontSize: 12,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            if (widget.locationService?.isLiveLocationActive(
                  widget.peer.peerId,
                ) ==
                true)
              _buildLiveSharingBanner(),
            Expanded(
              child: _messages.isEmpty
                  ? _buildEmptyState()
                  : ListView.builder(
                      controller: _scrollController,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
                      itemCount: _messages.length,
                      itemBuilder: (context, index) {
                        return _buildMessageBubble(_messages[index]);
                      },
                    ),
            ),
            _buildInputBar(),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.chat_bubble_outline,
              size: 56,
              color: Theme.of(context).colorScheme.outline,
            ),
            const SizedBox(height: 16),
            const Text(
              'No messages yet',
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Text(
              'Send a message to start communicating offline over BLE.',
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

  Widget _buildLiveSharingBanner() {
    final session = widget.locationService?.getActiveLiveSession(
      widget.peer.peerId,
    );
    final remainingMinutes = session?.remainingTime().inMinutes ?? 0;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: Colors.green.withValues(alpha: 0.15),
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: const BoxDecoration(
              color: Colors.green,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Sharing live location (~$remainingMinutes min remaining)',
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () {
              widget.locationService?.stopLiveLocation(widget.peer.peerId);
            },
            child: const Text(
              'Stop',
              style: TextStyle(color: Colors.red, fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _copyMessageText(String content) async {
    await Clipboard.setData(ClipboardData(text: content));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Message copied'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  IconData _statusIconFor(ChatMessageStatus status) {
    return switch (status) {
      ChatMessageStatus.sending => Icons.access_time,
      ChatMessageStatus.sent => Icons.done,
      ChatMessageStatus.delivered => Icons.done_all,
      ChatMessageStatus.failed => Icons.error_outline,
    };
  }

  Widget _buildMessageBubble(ChatMessage message) {
    if (LocationPayload.isLocationMessage(message.content)) {
      try {
        final payload = LocationPayload.decode(message.content);
        return LocationBubble(message: message, payload: payload);
      } catch (_) {}
    }

    final theme = Theme.of(context);
    final isOutgoing = message.isOutgoing;
    final metaColor =
        (isOutgoing
                ? theme.colorScheme.onPrimaryContainer
                : theme.colorScheme.onSurfaceVariant)
            .withValues(alpha: 0.72);

    return Align(
      alignment: isOutgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: () => _copyMessageText(message.content),
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          constraints: BoxConstraints(
            maxWidth: MediaQuery.of(context).size.width * 0.76,
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: isOutgoing
                ? theme.colorScheme.primaryContainer
                : theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(16),
              topRight: const Radius.circular(16),
              bottomLeft: Radius.circular(isOutgoing ? 16 : 4),
              bottomRight: Radius.circular(isOutgoing ? 4 : 16),
            ),
          ),
          child: Column(
            crossAxisAlignment: isOutgoing
                ? CrossAxisAlignment.end
                : CrossAxisAlignment.start,
            children: [
              SelectableText(
                message.content,
                style: TextStyle(
                  fontSize: 15,
                  color: isOutgoing
                      ? theme.colorScheme.onPrimaryContainer
                      : theme.colorScheme.onSurface,
                ),
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _formatTime(message.timestamp),
                    style: TextStyle(fontSize: 11, color: metaColor),
                  ),
                  if (isOutgoing) ...[
                    const SizedBox(width: 4),
                    Icon(
                      _statusIconFor(message.status),
                      size: 14,
                      color: message.status == ChatMessageStatus.failed
                          ? theme.colorScheme.error
                          : (message.status == ChatMessageStatus.delivered
                                ? theme.colorScheme.primary
                                : metaColor),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInputBar() {
    final theme = Theme.of(context);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border(
          top: BorderSide(
            color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
          ),
        ),
      ),
      child: Row(
        children: [
          if (widget.locationService != null) ...[
            IconButton(
              icon: const Icon(Icons.location_on_outlined),
              tooltip: 'Share Location',
              color: theme.colorScheme.primary,
              onPressed: _isPeerBlocked
                  ? null
                  : () {
                      LocationSharingSheet.show(
                        context: context,
                        locationService: widget.locationService!,
                        targetId: widget.peer.peerId,
                        targetName: widget.peer.displayName,
                        isGroup: false,
                      );
                    },
            ),
            const SizedBox(width: 4),
          ],
          Expanded(
            child: TextField(
              controller: _textController,
              enabled: !_isPeerBlocked,
              maxLines: 4,
              minLines: 1,
              textCapitalization: TextCapitalization.sentences,
              decoration: InputDecoration(
                hintText: _isPeerBlocked
                    ? 'Peer is blocked'
                    : 'Type an offline message...',
                filled: true,
                fillColor: theme.colorScheme.surfaceContainerHighest,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: BorderSide.none,
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: BorderSide.none,
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(24),
                  borderSide: BorderSide(
                    color: theme.colorScheme.primary,
                    width: 1.5,
                  ),
                ),
              ),
              onSubmitted: (_) => _sendMessage(),
            ),
          ),
          const SizedBox(width: 8),
          IconButton.filled(
            tooltip: 'Send message',
            onPressed: (_isSending || _isPeerBlocked) ? null : _sendMessage,
            icon: _isSending
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.send, size: 20),
          ),
        ],
      ),
    );
  }

  String _formatTime(DateTime time) {
    final local = time.toLocal();
    final hour = local.hour.toString().padLeft(2, '0');
    final minute = local.minute.toString().padLeft(2, '0');
    return '$hour:$minute';
  }
}
