import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app_log_entry.dart';

/// Non-intrusive diagnostic logger backed by an in-memory ring buffer (capped
/// at [maxEntries]) and a rotating local JSONL file (`offlink_app_logs.jsonl`).
class AppLogService {
  AppLogService({
    File? logFile,
    this.maxEntries = defaultMaxEntries,
    this.maxFileBytes = defaultMaxFileBytes,
    Future<Directory> Function()? directoryProvider,
  }) : assert(maxEntries > 0),
       assert(maxFileBytes > 0),
       _explicitLogFile = logFile,
       _directoryProvider =
           directoryProvider ?? getApplicationDocumentsDirectory;

  static const int defaultMaxEntries = 1000;
  static const int defaultMaxFileBytes = 512 * 1024;
  static const String defaultFileName = 'offlink_app_logs.jsonl';

  static final RegExp _sensitiveKeyPattern = RegExp(
    r'(key|secret|private|password|token|payload|content|ciphertext|plaintext|decrypted|nonce|mac|signature|passphrase)',
    caseSensitive: false,
  );

  final File? _explicitLogFile;
  final int maxEntries;
  final int maxFileBytes;
  final Future<Directory> Function() _directoryProvider;

  final ListQueue<AppLogEntry> _entries = ListQueue<AppLogEntry>();
  final ListQueue<String> _pendingLines = ListQueue<String>();
  final StreamController<List<AppLogEntry>> _streamController =
      StreamController<List<AppLogEntry>>.broadcast();

  File? _resolvedLogFile;
  bool _initialized = false;
  bool _disposed = false;
  bool _flushScheduled = false;
  int _sequence = 0;
  Future<void> _writeChain = Future<void>.value();

  /// Chronological snapshot of buffered entries (oldest to newest).
  List<AppLogEntry> get entries => List.unmodifiable(_entries);

  /// Broadcast stream emitting updated entry snapshots on new logs or clears.
  Stream<List<AppLogEntry>> get logStream => _streamController.stream;

  /// Resolves the JSONL log file and loads persisted entries from disk.
  Future<void> initialize() async {
    if (_initialized || _disposed) return;
    _initialized = true;

    try {
      final file = await _getLogFile();
      if (file == null) return;

      final rotatedFile = _rotatedFileFor(file);
      final loaded = <AppLogEntry>[];

      if (await rotatedFile.exists()) {
        await _readEntriesFromFile(rotatedFile, loaded);
      }
      if (await file.exists()) {
        await _readEntriesFromFile(file, loaded);
      }

      if (loaded.length > maxEntries) {
        loaded.removeRange(0, loaded.length - maxEntries);
      }

      for (final entry in loaded) {
        _appendToRingBuffer(entry);
      }
      _emitSnapshot();
    } catch (e) {
      debugPrint('[AppLogService] Failed to initialize log file: $e');
    }
  }

  /// Records a diagnostic event in memory and queues persistent JSONL append.
  void log({
    required AppLogLevel level,
    required AppLogCategory category,
    required String event,
    required String message,
    Map<String, Object?> metadata = const {},
    DateTime? timestamp,
  }) {
    if (_disposed) return;

    final now = (timestamp ?? DateTime.now()).toUtc();
    _sequence += 1;
    final sanitizedMeta = _sanitizeMetadata(metadata);

    final entry = AppLogEntry(
      id: '${now.microsecondsSinceEpoch}-$_sequence',
      timestamp: now,
      level: level,
      category: category,
      event: event,
      message: message,
      metadata: sanitizedMeta,
    );

    _appendToRingBuffer(entry);
    _emitSnapshot();
    _enqueueFileAppend(entry);
  }

  void debug(
    AppLogCategory category,
    String event,
    String message, {
    Map<String, Object?> metadata = const {},
  }) => log(
    level: AppLogLevel.debug,
    category: category,
    event: event,
    message: message,
    metadata: metadata,
  );

  void info(
    AppLogCategory category,
    String event,
    String message, {
    Map<String, Object?> metadata = const {},
  }) => log(
    level: AppLogLevel.info,
    category: category,
    event: event,
    message: message,
    metadata: metadata,
  );

  void warning(
    AppLogCategory category,
    String event,
    String message, {
    Map<String, Object?> metadata = const {},
  }) => log(
    level: AppLogLevel.warning,
    category: category,
    event: event,
    message: message,
    metadata: metadata,
  );

  void error(
    AppLogCategory category,
    String event,
    String message, {
    Map<String, Object?> metadata = const {},
  }) => log(
    level: AppLogLevel.error,
    category: category,
    event: event,
    message: message,
    metadata: metadata,
  );

  /// Clears all buffered and persisted log entries.
  Future<void> clear() async {
    if (_disposed) return;
    _entries.clear();
    _pendingLines.clear();
    _emitSnapshot();

    _scheduleDiskWrite(() async {
      try {
        final file = await _getLogFile();
        if (file == null) return;
        if (await file.exists()) {
          await file.delete();
        }
        final rotated = _rotatedFileFor(file);
        if (await rotated.exists()) {
          await rotated.delete();
        }
      } catch (e) {
        debugPrint('[AppLogService] Failed to clear log files: $e');
      }
    });
    await _writeChain;
  }

  /// Waits for all queued disk writes to complete (useful in tests/shutdown).
  Future<void> flush() => _writeChain;

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _writeChain;
    if (!_streamController.isClosed) {
      await _streamController.close();
    }
  }

  void _appendToRingBuffer(AppLogEntry entry) {
    while (_entries.length >= maxEntries) {
      _entries.removeFirst();
    }
    _entries.addLast(entry);
  }

  void _emitSnapshot() {
    if (!_disposed && !_streamController.isClosed) {
      _streamController.add(entries);
    }
  }

  Map<String, String> _sanitizeMetadata(Map<String, Object?> raw) {
    if (raw.isEmpty) return const {};
    final sanitized = <String, String>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      if (_sensitiveKeyPattern.hasMatch(key)) {
        sanitized[key] = '[REDACTED]';
      } else if (entry.value != null) {
        sanitized[key] = entry.value.toString();
      }
    }
    return Map.unmodifiable(sanitized);
  }

  void _scheduleDiskWrite(Future<void> Function() task) {
    _writeChain = Zone.root.run(() => _writeChain.then((_) => task()));
  }

  void _enqueueFileAppend(AppLogEntry entry) {
    _pendingLines.add('${entry.toJsonLine()}\n');
    if (_flushScheduled) return;
    _flushScheduled = true;
    _scheduleDiskWrite(_drainPendingLines);
  }

  Future<void> _drainPendingLines() async {
    _flushScheduled = false;
    if (_pendingLines.isEmpty) return;

    try {
      final file = await _getLogFile();
      if (file == null) {
        _pendingLines.clear();
        return;
      }

      if (!await file.parent.exists()) {
        await file.parent.create(recursive: true);
      }

      var currentLength = await file.exists() ? await file.length() : 0;
      while (_pendingLines.isNotEmpty) {
        final firstLine = _pendingLines.first;
        if (currentLength > 0 &&
            currentLength + firstLine.length > maxFileBytes) {
          final rotated = _rotatedFileFor(file);
          if (await rotated.exists()) {
            await rotated.delete();
          }
          if (await file.exists()) {
            await file.rename(rotated.path);
          }
          currentLength = 0;
        }

        final buffer = StringBuffer();
        while (_pendingLines.isNotEmpty) {
          final next = _pendingLines.first;
          if (currentLength + buffer.length + next.length > maxFileBytes &&
              (currentLength > 0 || buffer.isNotEmpty)) {
            break;
          }
          buffer.write(_pendingLines.removeFirst());
        }

        final chunk = buffer.toString();
        await file.writeAsString(chunk, mode: FileMode.append, flush: true);
        currentLength += chunk.length;
      }
    } catch (e) {
      debugPrint('[AppLogService] Failed to persist log entry: $e');
    }
  }

  Future<File?> _getLogFile() async {
    if (_resolvedLogFile != null) return _resolvedLogFile;
    if (_explicitLogFile != null) {
      _resolvedLogFile = _explicitLogFile;
      return _resolvedLogFile;
    }
    try {
      final dir = await _directoryProvider();
      _resolvedLogFile = File(p.join(dir.path, defaultFileName));
      return _resolvedLogFile;
    } catch (_) {
      return null;
    }
  }

  File _rotatedFileFor(File activeFile) {
    final dir = activeFile.parent.path;
    final base = p.basenameWithoutExtension(activeFile.path);
    final ext = p.extension(activeFile.path);
    return File(p.join(dir, '$base.1$ext'));
  }

  Future<void> _readEntriesFromFile(File file, List<AppLogEntry> out) async {
    try {
      final lines = await file.readAsLines();
      for (final line in lines) {
        final entry = AppLogEntry.fromJsonLine(line);
        if (entry != null) {
          out.add(entry);
        }
      }
    } catch (e) {
      debugPrint('[AppLogService] Failed reading log file ${file.path}: $e');
    }
  }
}
