import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../domain/identity/identity_manager.dart';
import '../../domain/logging/app_log_service.dart';
import '../../domain/security/peer_security_repository.dart';
import '../logs/app_logs_page.dart';
import '../logs/chat_logs_page.dart';
import '../../domain/group/group_repository.dart';
import '../../domain/messaging/conversation_repository.dart';
import '../../domain/messaging/message_repository.dart';
import 'app_theme_controller.dart';

/// Application metadata matching `pubspec.yaml` (`version: 0.1.0-alpha.7+7`).
class OfflinkAppInfo {
  static const String appName = 'Offlink';
  static const String version = '0.1.0-alpha.7';
  static const String buildNumber = '7';
  static const int databaseSchemaVersion = 4;
}

/// Settings screen providing theme selection, privacy overview, storage
/// details, and application version/build information.
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    this.themeController,
    this.identityManager,
    this.appLogService,
    this.securityRepository,
    this.messageRepository,
    this.conversationRepository,
    this.groupRepository,
    this.onOpenBlockedPeers,
  });

  final AppThemeController? themeController;
  final IdentityManager? identityManager;
  final AppLogService? appLogService;
  final PeerSecurityRepository? securityRepository;
  final MessageRepository? messageRepository;
  final ConversationRepository? conversationRepository;
  final GroupRepository? groupRepository;
  final VoidCallback? onOpenBlockedPeers;

  String _shortNodeId(String nodeId) =>
      nodeId.length > 16 ? '${nodeId.substring(0, 16)}...' : nodeId;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final identity = identityManager?.currentIdentity;

    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (identity != null) ...[
            _SectionHeader(title: 'Identity', theme: theme),
            Card(
              child: Column(
                children: [
                  ListTile(
                    leading: const CircleAvatar(child: Icon(Icons.person)),
                    title: Text(identity.username),
                    subtitle: Text('Node ID: ${_shortNodeId(identity.nodeId)}'),
                    trailing: IconButton(
                      tooltip: 'Copy Node ID',
                      icon: const Icon(Icons.copy_outlined),
                      onPressed: () async {
                        await Clipboard.setData(
                          ClipboardData(text: identity.nodeId),
                        );
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('Node ID copied.')),
                          );
                        }
                      },
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
          ],
          _SectionHeader(title: 'Appearance', theme: theme),
          Card(
            child: ValueListenableBuilder<ThemeMode>(
              valueListenable:
                  themeController ?? ValueNotifier<ThemeMode>(ThemeMode.system),
              builder: (context, currentMode, _) {
                return Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('Theme', style: theme.textTheme.titleMedium),
                      const SizedBox(height: 12),
                      SizedBox(
                        width: double.infinity,
                        child: SegmentedButton<ThemeMode>(
                          segments: const [
                            ButtonSegment<ThemeMode>(
                              value: ThemeMode.system,
                              label: Text('System'),
                              icon: Icon(Icons.brightness_auto_outlined),
                            ),
                            ButtonSegment<ThemeMode>(
                              value: ThemeMode.light,
                              label: Text('Light'),
                              icon: Icon(Icons.light_mode_outlined),
                            ),
                            ButtonSegment<ThemeMode>(
                              value: ThemeMode.dark,
                              label: Text('Dark'),
                              icon: Icon(Icons.dark_mode_outlined),
                            ),
                          ],
                          selected: {currentMode},
                          onSelectionChanged: themeController == null
                              ? null
                              : (selection) {
                                  if (selection.isNotEmpty) {
                                    themeController!.setThemeMode(
                                      selection.first,
                                    );
                                  }
                                },
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 16),
          _SectionHeader(title: 'Privacy & Security', theme: theme),
          Card(
            child: Column(
              children: [
                const ListTile(
                  leading: Icon(Icons.lock_outline),
                  title: Text('End-to-End Encrypted Messaging'),
                  subtitle: Text(
                    'Messages and group payloads are encrypted before BLE transport.',
                  ),
                ),
                const Divider(height: 1),
                const ListTile(
                  leading: Icon(Icons.visibility_off_outlined),
                  title: Text('Diagnostic Log Privacy'),
                  subtitle: Text(
                    'App Logs exclude decrypted message content, private keys, and session secrets.',
                  ),
                ),
                if (onOpenBlockedPeers != null &&
                    securityRepository != null) ...[
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(Icons.block_outlined),
                    title: const Text('Blocked Peers'),
                    subtitle: const Text(
                      'Review and unblock peers on this device',
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: onOpenBlockedPeers,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),
          _SectionHeader(title: 'Storage & Logs', theme: theme),
          Card(
            child: Column(
              children: [
                const ListTile(
                  leading: Icon(Icons.storage_outlined),
                  title: Text('Message Database'),
                  subtitle: Text(
                    'offlink.sqlite (Drift schema v${OfflinkAppInfo.databaseSchemaVersion})',
                  ),
                ),
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.description_outlined),
                  title: const Text('Diagnostic Log Buffer'),
                  subtitle: Text(
                    appLogService != null
                        ? '${AppLogService.defaultFileName} • '
                              '${appLogService!.entries.length}/'
                              '${appLogService!.maxEntries} buffered entries'
                        : '${AppLogService.defaultFileName} • Unavailable',
                  ),
                ),
                if (messageRepository != null) ...[
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(Icons.forum_outlined),
                    title: const Text('Open Chat Logs'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => ChatLogsPage(
                            messageRepository: messageRepository,
                            conversationRepository: conversationRepository,
                            groupRepository: groupRepository,
                            identityManager: identityManager,
                          ),
                        ),
                      );
                    },
                  ),
                ],
                if (appLogService != null) ...[
                  const Divider(height: 1),
                  ListTile(
                    leading: const Icon(Icons.terminal_outlined),
                    title: const Text('Open App Logs'),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) =>
                              AppLogsPage(appLogService: appLogService),
                        ),
                      );
                    },
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),
          _SectionHeader(title: 'About', theme: theme),
          const Card(
            child: ListTile(
              leading: Icon(Icons.info_outline),
              title: Text(OfflinkAppInfo.appName),
              subtitle: Text(
                'Version ${OfflinkAppInfo.version} (Build ${OfflinkAppInfo.buildNumber})',
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, required this.theme});

  final String title;
  final ThemeData theme;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 8),
      child: Text(
        title,
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
