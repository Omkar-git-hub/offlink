import 'package:flutter/material.dart';

import '../../domain/logging/app_log_entry.dart';
import '../../domain/logging/app_log_service.dart';

enum _TimeWindowFilter { all, last15m, last1h, last24h }

/// Dedicated screen for diagnostic application logs (BLE, discovery,
/// messaging events, delivery failures, recovery, and errors).
class AppLogsPage extends StatefulWidget {
  const AppLogsPage({super.key, required this.appLogService});

  final AppLogService? appLogService;

  @override
  State<AppLogsPage> createState() => _AppLogsPageState();
}

class _AppLogsPageState extends State<AppLogsPage> {
  final TextEditingController _searchController = TextEditingController();
  AppLogLevel? _levelFilter;
  AppLogCategory? _categoryFilter;
  _TimeWindowFilter _timeFilter = _TimeWindowFilter.all;
  String _searchQuery = '';

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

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

  Color _levelColor(BuildContext context, AppLogLevel level) {
    return switch (level) {
      AppLogLevel.debug => Theme.of(context).colorScheme.outline,
      AppLogLevel.info => Theme.of(context).colorScheme.primary,
      AppLogLevel.warning => Colors.orange,
      AppLogLevel.error => Theme.of(context).colorScheme.error,
    };
  }

  IconData _levelIcon(AppLogLevel level) {
    return switch (level) {
      AppLogLevel.debug => Icons.bug_report_outlined,
      AppLogLevel.info => Icons.info_outline,
      AppLogLevel.warning => Icons.warning_amber_rounded,
      AppLogLevel.error => Icons.error_outline,
    };
  }

  List<AppLogEntry> _applyFilters(List<AppLogEntry> rawEntries) {
    final now = DateTime.now().toUtc();
    final cutoff = switch (_timeFilter) {
      _TimeWindowFilter.all => null,
      _TimeWindowFilter.last15m => now.subtract(const Duration(minutes: 15)),
      _TimeWindowFilter.last1h => now.subtract(const Duration(hours: 1)),
      _TimeWindowFilter.last24h => now.subtract(const Duration(hours: 24)),
    };

    final q = _searchQuery.trim().toLowerCase();
    final filtered = rawEntries.where((entry) {
      if (_levelFilter != null && entry.level != _levelFilter) return false;
      if (_categoryFilter != null && entry.category != _categoryFilter) {
        return false;
      }
      if (cutoff != null && entry.timestamp.isBefore(cutoff)) return false;

      if (q.isEmpty) return true;
      final metaHit = entry.metadata.entries.any(
        (m) =>
            m.key.toLowerCase().contains(q) ||
            m.value.toLowerCase().contains(q),
      );
      return entry.event.toLowerCase().contains(q) ||
          entry.message.toLowerCase().contains(q) ||
          entry.category.name.toLowerCase().contains(q) ||
          metaHit;
    }).toList();

    return filtered.reversed.toList();
  }

  Future<void> _confirmClear() async {
    final service = widget.appLogService;
    if (service == null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear App Logs?'),
        content: const Text(
          'This removes all buffered and persisted diagnostic logs.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await service.clear();
    }
  }

  void _showEntryDetails(AppLogEntry entry) {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(entry.event),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              _detailRow('Timestamp', _formatTimestamp(entry.timestamp)),
              _detailRow('Level', entry.level.name.toUpperCase()),
              _detailRow('Category', entry.category.name),
              _detailRow('Message', entry.message),
              if (entry.metadata.isNotEmpty) ...[
                const SizedBox(height: 8),
                const Text(
                  'Metadata',
                  style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
                ),
                const SizedBox(height: 4),
                ...entry.metadata.entries.map(
                  (e) => SelectableText(
                    '${e.key}: ${e.value}',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ],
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
    final service = widget.appLogService;

    return Scaffold(
      appBar: AppBar(
        title: const Text('App Logs'),
        actions: [
          if (service != null)
            IconButton(
              tooltip: 'Clear logs',
              icon: const Icon(Icons.delete_outline),
              onPressed: _confirmClear,
            ),
        ],
      ),
      body: service == null
          ? const Center(child: Text('Diagnostic logging is unavailable.'))
          : Column(
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  child: const Text(
                    'Diagnostic events only. Message contents and keys are never logged.',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
                  child: TextField(
                    controller: _searchController,
                    decoration: InputDecoration(
                      hintText: 'Search events, errors, peer IDs...',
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
                    children: [
                      DropdownButton<_TimeWindowFilter>(
                        value: _timeFilter,
                        onChanged: (val) {
                          if (val != null) setState(() => _timeFilter = val);
                        },
                        items: const [
                          DropdownMenuItem(
                            value: _TimeWindowFilter.all,
                            child: Text('All time'),
                          ),
                          DropdownMenuItem(
                            value: _TimeWindowFilter.last15m,
                            child: Text('Last 15m'),
                          ),
                          DropdownMenuItem(
                            value: _TimeWindowFilter.last1h,
                            child: Text('Last 1h'),
                          ),
                          DropdownMenuItem(
                            value: _TimeWindowFilter.last24h,
                            child: Text('Last 24h'),
                          ),
                        ],
                      ),
                      const SizedBox(width: 8),
                      ChoiceChip(
                        label: const Text('All Levels'),
                        selected: _levelFilter == null,
                        onSelected: (_) => setState(() => _levelFilter = null),
                      ),
                      const SizedBox(width: 6),
                      ...AppLogLevel.values.map(
                        (lvl) => Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(lvl.name.toUpperCase()),
                            selected: _levelFilter == lvl,
                            onSelected: (_) => setState(
                              () => _levelFilter = _levelFilter == lvl
                                  ? null
                                  : lvl,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 2,
                  ),
                  child: Row(
                    children: [
                      ChoiceChip(
                        label: const Text('All Events'),
                        selected: _categoryFilter == null,
                        onSelected: (_) =>
                            setState(() => _categoryFilter = null),
                      ),
                      const SizedBox(width: 6),
                      ...AppLogCategory.values.map(
                        (cat) => Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: ChoiceChip(
                            label: Text(cat.name),
                            selected: _categoryFilter == cat,
                            onSelected: (_) => setState(
                              () => _categoryFilter = _categoryFilter == cat
                                  ? null
                                  : cat,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: StreamBuilder<List<AppLogEntry>>(
                    stream: service.logStream,
                    initialData: service.entries,
                    builder: (context, snapshot) {
                      final all = snapshot.data ?? const [];
                      final filtered = _applyFilters(all);
                      if (filtered.isEmpty) {
                        return const Center(
                          child: Text('No diagnostic logs match.'),
                        );
                      }
                      return ListView.separated(
                        padding: const EdgeInsets.all(12),
                        itemCount: filtered.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 6),
                        itemBuilder: (context, index) {
                          final entry = filtered[index];
                          final color = _levelColor(context, entry.level);
                          return Card(
                            child: ListTile(
                              onTap: () => _showEntryDetails(entry),
                              leading: Icon(
                                _levelIcon(entry.level),
                                color: color,
                              ),
                              title: Text(
                                '${entry.event} (${entry.category.name})',
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 14,
                                ),
                              ),
                              subtitle: Text(
                                '${entry.message}\n${_formatTimestamp(entry.timestamp)}',
                              ),
                              isThreeLine: true,
                              trailing: Text(
                                entry.level.name.toUpperCase(),
                                style: TextStyle(
                                  color: color,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 11,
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
            ),
    );
  }
}
