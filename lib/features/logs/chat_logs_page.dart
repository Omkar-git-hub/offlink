import 'package:flutter/material.dart';

import '../../domain/group/group_repository.dart';
import '../../domain/identity/identity_manager.dart';
import '../../domain/location/location_payload.dart';
import '../../domain/messaging/chat_message.dart';
import '../../domain/messaging/conversation_repository.dart';
import '../../domain/messaging/message_repository.dart';

enum _ChatLogFilter { all, incoming, outgoing, group, failed }

/// Dedicated screen displaying persisted chat message logs from existing
/// Drift message, conversation, and group tables without duplicating storage.
class ChatLogsPage extends StatefulWidget {
  const ChatLogsPage({
    super.key,
    required this.messageRepository,
    this.conversationRepository,
    this.groupRepository,
    this.identityManager,
  });

  final MessageRepository? messageRepository;
  final ConversationRepository? conversationRepository;
  final GroupRepository? groupRepository;
  final IdentityManager? identityManager;

  @override
  State<ChatLogsPage> createState() => _ChatLogsPageState();
}

class _ChatLogsPageState extends State<ChatLogsPage> {
  final TextEditingController _searchController = TextEditingController();
  _ChatLogFilter _filter = _ChatLogFilter.all;
  String _searchQuery = '';
  Map<String, String> _peerNames = {};
  Map<String, String> _groupNames = {};

  @override
  void initState() {
    super.initState();
    _loadLookupMetadata();
  }

  Future<void> _loadLookupMetadata() async {
    final peerNames = <String, String>{};
    final groupNames = <String, String>{};

    try {
      final conversations =
          await widget.conversationRepository?.getAllConversations() ??
          const [];
      for (final conv in conversations) {
        if (conv.id.startsWith('group-')) {
          groupNames[conv.peerNodeId] = conv.peerDisplayName;
        } else {
          peerNames[conv.peerNodeId] = conv.peerDisplayName;
        }
      }
    } catch (_) {}

    try {
      final groups = await widget.groupRepository?.getAllGroups() ?? const [];
      for (final group in groups) {
        groupNames[group.id] = group.name;
      }
    } catch (_) {}

    if (mounted) {
      setState(() {
        _peerNames = peerNames;
        _groupNames = groupNames;
      });
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  String? _extractGroupId(ChatMessage msg) {
    if (msg.conversationId.startsWith('group-')) {
      return msg.conversationId.substring('group-'.length);
    }
    return null;
  }

  LocationPayload? _tryDecodeLocation(String content) {
    if (!LocationPayload.isLocationMessage(content)) {
      return null;
    }
    try {
      return LocationPayload.decode(content);
    } catch (_) {
      return null;
    }
  }

  String _deriveMessageType(ChatMessage msg) {
    if (_tryDecodeLocation(msg.content) != null) {
      return 'location';
    }
    if (msg.conversationId.startsWith('group-')) {
      return 'group';
    }
    return 'text';
  }

  String _resolveNodeLabel(String nodeId) {
    final localIdentity = widget.identityManager?.currentIdentity;
    if (localIdentity != null && nodeId == localIdentity.nodeId) {
      return '${localIdentity.username} (You)';
    }
    if (_peerNames.containsKey(nodeId)) {
      return _peerNames[nodeId]!;
    }
    if (_groupNames.containsKey(nodeId)) {
      return _groupNames[nodeId]!;
    }
    return _shortId(nodeId);
  }

  String _shortId(String id) =>
      id.length > 10 ? '${id.substring(0, 10)}...' : id;

  String _formatTimestamp(DateTime dt) {
    final local = dt.toLocal();
    final y = local.year.toString().padLeft(4, '0');
    final m = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    final ss = local.second.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm:$ss';
  }

  String _displayContent(ChatMessage msg) {
    final location = _tryDecodeLocation(msg.content);
    if (location != null) {
      return '[Location] ${location.latitude.toStringAsFixed(5)}, '
          '${location.longitude.toStringAsFixed(5)} (${location.sharingType.name})';
    }
    return msg.content;
  }

  List<ChatMessage> _applyFilters(List<ChatMessage> messages) {
    final q = _searchQuery.trim().toLowerCase();
    return messages.where((msg) {
      switch (_filter) {
        case _ChatLogFilter.incoming:
          if (msg.isOutgoing) return false;
        case _ChatLogFilter.outgoing:
          if (!msg.isOutgoing) return false;
        case _ChatLogFilter.group:
          if (_extractGroupId(msg) == null) return false;
        case _ChatLogFilter.failed:
          if (msg.status != ChatMessageStatus.failed) return false;
        case _ChatLogFilter.all:
          break;
      }

      if (q.isEmpty) return true;
      final groupId = _extractGroupId(msg) ?? '';
      final senderName = _resolveNodeLabel(msg.senderNodeId).toLowerCase();
      final receiverName = _resolveNodeLabel(msg.recipientNodeId).toLowerCase();
      return msg.id.toLowerCase().contains(q) ||
          msg.content.toLowerCase().contains(q) ||
          msg.senderNodeId.toLowerCase().contains(q) ||
          msg.recipientNodeId.toLowerCase().contains(q) ||
          msg.conversationId.toLowerCase().contains(q) ||
          groupId.toLowerCase().contains(q) ||
          senderName.contains(q) ||
          receiverName.contains(q);
    }).toList();
  }

  void _showMessageDetails(ChatMessage msg) {
    final groupId = _extractGroupId(msg);
    final messageType = _deriveMessageType(msg);
    final groupName = groupId != null ? _groupNames[groupId] : null;

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(
              msg.isOutgoing ? Icons.call_made : Icons.call_received,
              size: 20,
              color: msg.isOutgoing ? Colors.blue : Colors.green,
            ),
            const SizedBox(width: 8),
            const Expanded(child: Text('Chat Log Details')),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              _detailRow('Message ID', msg.id),
              _detailRow('Direction', msg.isOutgoing ? 'Outgoing' : 'Incoming'),
              _detailRow('Type', messageType),
              _detailRow('Status', msg.status.name),
              _detailRow('Timestamp', _formatTimestamp(msg.timestamp)),
              _detailRow(
                'Sender',
                '${_resolveNodeLabel(msg.senderNodeId)} (${msg.senderNodeId})',
              ),
              _detailRow(
                'Receiver',
                '${_resolveNodeLabel(msg.recipientNodeId)} (${msg.recipientNodeId})',
              ),
              _detailRow('Conversation ID', msg.conversationId),
              if (groupId != null)
                _detailRow(
                  'Group',
                  groupName != null ? '$groupName ($groupId)' : groupId,
                ),
              const SizedBox(height: 8),
              const Text(
                'Content',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
              ),
              const SizedBox(height: 4),
              SelectableText(_displayContent(msg)),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Widget _detailRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
          ),
          SelectableText(value, style: const TextStyle(fontSize: 13)),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final repo = widget.messageRepository;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Chat Logs'),
        actions: [
          IconButton(
            tooltip: 'Refresh metadata',
            icon: const Icon(Icons.refresh),
            onPressed: _loadLookupMetadata,
          ),
        ],
      ),
      body: repo == null
          ? const Center(child: Text('Message storage is unavailable.'))
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
                  child: TextField(
                    controller: _searchController,
                    decoration: InputDecoration(
                      hintText: 'Search message ID, sender, content, group...',
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: _searchQuery.isNotEmpty
                          ? IconButton(
                              icon: const Icon(Icons.clear),
                              onPressed: () {
                                _searchController.clear();
                                setState(() => _searchQuery = '');
                              },
                            )
                          : null,
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    onChanged: (value) => setState(() => _searchQuery = value),
                  ),
                ),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 4,
                  ),
                  child: Row(
                    children: _ChatLogFilter.values.map((f) {
                      final label = switch (f) {
                        _ChatLogFilter.all => 'All',
                        _ChatLogFilter.incoming => 'Incoming',
                        _ChatLogFilter.outgoing => 'Outgoing',
                        _ChatLogFilter.group => 'Group',
                        _ChatLogFilter.failed => 'Failed',
                      };
                      return Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: FilterChip(
                          label: Text(label),
                          selected: _filter == f,
                          onSelected: (_) => setState(() => _filter = f),
                        ),
                      );
                    }).toList(),
                  ),
                ),
                Expanded(
                  child: StreamBuilder<List<ChatMessage>>(
                    stream: repo.watchAllMessages(limit: 500),
                    builder: (context, snapshot) {
                      if (snapshot.connectionState == ConnectionState.waiting &&
                          !snapshot.hasData) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      final all = snapshot.data ?? const [];
                      final filtered = _applyFilters(all);

                      if (filtered.isEmpty) {
                        return const Center(
                          child: Text('No chat log entries match.'),
                        );
                      }

                      return ListView.separated(
                        padding: const EdgeInsets.all(12),
                        itemCount: filtered.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final msg = filtered[index];
                          final groupId = _extractGroupId(msg);
                          final msgType = _deriveMessageType(msg);
                          final sender = _resolveNodeLabel(msg.senderNodeId);
                          final receiver = groupId != null
                              ? (_groupNames[groupId] ?? _shortId(groupId))
                              : _resolveNodeLabel(msg.recipientNodeId);

                          return Card(
                            child: ListTile(
                              onTap: () => _showMessageDetails(msg),
                              leading: CircleAvatar(
                                child: Icon(
                                  msg.isOutgoing
                                      ? Icons.call_made
                                      : Icons.call_received,
                                  size: 18,
                                ),
                              ),
                              title: Text(
                                _displayContent(msg),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: Text(
                                '$sender -> $receiver\n'
                                '${_formatTimestamp(msg.timestamp)} | '
                                '$msgType | ${msg.status.name}',
                              ),
                              isThreeLine: true,
                              trailing: const Icon(Icons.chevron_right),
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }
}
