import 'dart:convert';

enum AppLogLevel { debug, info, warning, error }

enum AppLogCategory { ble, discovery, messaging, recovery, system }

/// Structured, privacy-safe application diagnostic log entry.
class AppLogEntry {
  const AppLogEntry({
    required this.id,
    required this.timestamp,
    required this.level,
    required this.category,
    required this.event,
    required this.message,
    this.metadata = const {},
  });

  final String id;
  final DateTime timestamp;
  final AppLogLevel level;
  final AppLogCategory category;
  final String event;
  final String message;
  final Map<String, String> metadata;

  Map<String, dynamic> toJson() => {
    'id': id,
    'timestamp': timestamp.toUtc().toIso8601String(),
    'level': level.name,
    'category': category.name,
    'event': event,
    'message': message,
    if (metadata.isNotEmpty) 'metadata': metadata,
  };

  String toJsonLine() => jsonEncode(toJson());

  static AppLogEntry? fromJsonLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map<String, dynamic>) return null;
      return fromJson(decoded);
    } catch (_) {
      return null;
    }
  }

  static AppLogEntry? fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final timestampRaw = json['timestamp'];
    final event = json['event'];
    final message = json['message'];
    if (id is! String ||
        timestampRaw is! String ||
        event is! String ||
        message is! String) {
      return null;
    }

    final parsedTime = DateTime.tryParse(timestampRaw)?.toUtc();
    if (parsedTime == null) return null;

    final levelName = json['level'] as String? ?? 'info';
    final categoryName = json['category'] as String? ?? 'system';

    final level = AppLogLevel.values.firstWhere(
      (e) => e.name == levelName,
      orElse: () => AppLogLevel.info,
    );
    final category = AppLogCategory.values.firstWhere(
      (e) => e.name == categoryName,
      orElse: () => AppLogCategory.system,
    );

    final rawMetadata = json['metadata'];
    final metadata = <String, String>{};
    if (rawMetadata is Map) {
      for (final entry in rawMetadata.entries) {
        if (entry.key != null && entry.value != null) {
          metadata[entry.key.toString()] = entry.value.toString();
        }
      }
    }

    return AppLogEntry(
      id: id,
      timestamp: parsedTime,
      level: level,
      category: category,
      event: event,
      message: message,
      metadata: Map.unmodifiable(metadata),
    );
  }
}
