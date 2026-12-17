import 'package:flutter/material.dart';

import '../../domain/location/location_payload.dart';
import '../../domain/messaging/conversation.dart';
import '../../domain/messaging/conversation_repository.dart';

/// Dedicated conversation list view displaying 1-to-1 and group chats
/// from [ConversationRepository] with search, unread badges, timestamps,
/// and live connection status indicators.
class ConversationsView extends StatefulWidget {
  const ConversationsView({
    super.key,
    required this.conversationRepository,
    required this.connectedPeerIds,
    required this.onOpenConversation,
    this.isPeerConnected,
  });

  final ConversationRepository? conversationRepository;
  final Set<String> connectedPeerIds;
  final ValueChanged<Conversation> onOpenConversation;
  final bool Function(Conversation conversation)? isPeerConnected;

  @override
  State<ConversationsView> createState() => _ConversationsViewState();
}

class _ConversationsViewState extends State<ConversationsView> {
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  String _formatLastMessage(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return 'No messages yet';
    }
    if (LocationPayload.isLocationMessage(raw)) {
      try {
        final loc = LocationPayload.decode(raw);
        return loc.isLive ? 'Sharing live location' : 'Shared location';
      } catch (_) {
        return 'Shared location';
      }
    }
    return raw;
  }

  String _formatTimestamp(DateTime utcTime) {
    final local = utcTime.toLocal();
    final now = DateTime.now();
    final isToday =
        local.year == now.year &&
        local.month == now.month &&
        local.day == now.day;
    if (isToday) {
      final h = local.hour.toString().padLeft(2, '0');
      final m = local.minute.toString().padLeft(2, '0');
      return '$h:$m';
    }
    final m = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    return '$m/$d';
  }

  bool _checkConnected(Conversation conv) {
    if (conv.id.startsWith('group-')) return false;
    if (widget.isPeerConnected != null) {
      return widget.isPeerConnected!(conv);
    }
    return widget.connectedPeerIds.contains(conv.peerNodeId) ||
        widget.connectedPeerIds.contains(conv.id);
  }

  @override
  Widget build(BuildContext context) {
    final repo = widget.conversationRepository;
    final theme = Theme.of(context);

    if (repo == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            'Conversation history is unavailable.',
            style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
          ),
        ),
      );
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: TextField(
            controller: _searchController,
            decoration: InputDecoration(
              hintText: 'Search conversations...',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _searchQuery.isNotEmpty
                  ? IconButton(
                      tooltip: 'Clear search',
                      icon: const Icon(Icons.clear),
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _searchQuery = '');
                      },
                    )
                  : null,
              isDense: true,
            ),
            onChanged: (val) => setState(() => _searchQuery = val),
          ),
        ),
        Expanded(
          child: StreamBuilder<List<Conversation>>(
            stream: repo.watchAllConversations(),
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting &&
                  !snapshot.hasData) {
                return const Center(child: CircularProgressIndicator());
              }

              final all = snapshot.data ?? const [];
              final q = _searchQuery.trim().toLowerCase();
              final filtered = q.isEmpty
                  ? all
                  : all.where((c) {
                      final preview = _formatLastMessage(
                        c.lastMessage,
                      ).toLowerCase();
                      return c.peerDisplayName.toLowerCase().contains(q) ||
                          c.peerNodeId.toLowerCase().contains(q) ||
                          preview.contains(q);
                    }).toList();

              if (filtered.isEmpty) {
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.chat_bubble_outline,
                          size: 48,
                          color: theme.colorScheme.outline,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          all.isEmpty
                              ? 'No conversations yet'
                              : 'No matching conversations',
                          style: theme.textTheme.titleMedium,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          all.isEmpty
                              ? 'Connect with a nearby user or create a group to start messaging.'
                              : 'Try searching with a different name or keyword.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }

              return ListView.separated(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
                itemCount: filtered.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (context, index) {
                  final conv = filtered[index];
                  final isGroup = conv.id.startsWith('group-');
                  final connected = _checkConnected(conv);
                  final preview = _formatLastMessage(conv.lastMessage);
                  final hasUnread = conv.unreadCount > 0;

                  return Card(
                    child: ListTile(
                      minVerticalPadding: 12,
                      onTap: () => widget.onOpenConversation(conv),
                      leading: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          CircleAvatar(
                            backgroundColor: isGroup
                                ? theme.colorScheme.secondaryContainer
                                : theme.colorScheme.primaryContainer,
                            child: isGroup
                                ? Icon(
                                    Icons.groups_outlined,
                                    color:
                                        theme.colorScheme.onSecondaryContainer,
                                  )
                                : Text(
                                    conv.peerDisplayName.isNotEmpty
                                        ? conv.peerDisplayName[0].toUpperCase()
                                        : '?',
                                    style: TextStyle(
                                      color:
                                          theme.colorScheme.onPrimaryContainer,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                          ),
                          if (!isGroup)
                            Positioned(
                              right: -1,
                              bottom: -1,
                              child: Container(
                                width: 12,
                                height: 12,
                                decoration: BoxDecoration(
                                  color: connected
                                      ? Colors.green
                                      : theme.colorScheme.outlineVariant,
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
                      title: Row(
                        children: [
                          Expanded(
                            child: Text(
                              conv.peerDisplayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: hasUnread
                                    ? FontWeight.w700
                                    : FontWeight.w600,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            _formatTimestamp(conv.updatedAt),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: hasUnread
                                  ? theme.colorScheme.primary
                                  : theme.colorScheme.onSurfaceVariant,
                              fontWeight: hasUnread
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                            ),
                          ),
                        ],
                      ),
                      subtitle: Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                preview,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: hasUnread
                                      ? theme.colorScheme.onSurface
                                      : theme.colorScheme.onSurfaceVariant,
                                  fontWeight: hasUnread
                                      ? FontWeight.w500
                                      : FontWeight.normal,
                                ),
                              ),
                            ),
                            if (hasUnread) ...[
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: theme.colorScheme.primary,
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Text(
                                  conv.unreadCount > 99
                                      ? '99+'
                                      : '${conv.unreadCount}',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    color: theme.colorScheme.onPrimary,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }
}
