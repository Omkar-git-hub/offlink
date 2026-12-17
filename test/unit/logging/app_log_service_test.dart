import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/domain/logging/app_log_entry.dart';
import 'package:offlink/domain/logging/app_log_service.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('offlink_app_log_test_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('enforces in-memory ring buffer cap', () async {
    final logFile = File(p.join(tempDir.path, 'offlink_app_logs.jsonl'));
    final service = AppLogService(logFile: logFile, maxEntries: 5);
    await service.initialize();

    for (var i = 0; i < 8; i++) {
      service.info(
        AppLogCategory.ble,
        'event_$i',
        'Message $i',
        metadata: {'index': i},
      );
    }

    expect(service.entries.length, 5);
    expect(service.entries.first.event, 'event_3');
    expect(service.entries.last.event, 'event_7');

    await service.dispose();
  });

  test(
    'defaults to 1000-entry ring buffer and offlink_app_logs.jsonl',
    () async {
      final service = AppLogService(directoryProvider: () async => tempDir);
      await service.initialize();

      expect(service.maxEntries, 1000);
      for (var i = 0; i < 1005; i++) {
        service.info(AppLogCategory.system, 'tick_$i', 'Tick $i');
      }
      await service.flush();

      expect(service.entries.length, 1000);
      expect(service.entries.first.event, 'tick_5');
      expect(service.entries.last.event, 'tick_1004');
      expect(
        await File(p.join(tempDir.path, 'offlink_app_logs.jsonl')).exists(),
        isTrue,
      );

      await service.dispose();
    },
  );

  test('persists logs to JSONL and reloads across restarts', () async {
    final logFile = File(p.join(tempDir.path, 'offlink_app_logs.jsonl'));
    final writer = AppLogService(logFile: logFile);
    await writer.initialize();

    writer.info(
      AppLogCategory.ble,
      'ble_peer_connected',
      'Peer connected: peer-1',
      metadata: {'peerId': 'peer-1'},
    );
    writer.error(
      AppLogCategory.recovery,
      'recovery_failed',
      'Recovery failed for peer-1',
      metadata: {'peerId': 'peer-1', 'attempt': 2},
    );
    await writer.flush();
    await writer.dispose();

    final reader = AppLogService(logFile: logFile);
    await reader.initialize();

    expect(reader.entries.length, 2);
    expect(reader.entries[0].event, 'ble_peer_connected');
    expect(reader.entries[0].metadata['peerId'], 'peer-1');
    expect(reader.entries[1].level, AppLogLevel.error);
    expect(reader.entries[1].event, 'recovery_failed');

    await reader.dispose();
  });

  test('rotates active JSONL file when maxFileBytes is exceeded', () async {
    final logFile = File(p.join(tempDir.path, 'offlink_app_logs.jsonl'));
    final rotatedFile = File(p.join(tempDir.path, 'offlink_app_logs.1.jsonl'));
    final service = AppLogService(
      logFile: logFile,
      maxEntries: 100,
      maxFileBytes: 500,
    );
    await service.initialize();

    for (var i = 0; i < 6; i++) {
      service.info(
        AppLogCategory.messaging,
        'packet_received',
        'Packet $i received over BLE transport',
        metadata: {'messageId': 'msg-$i'},
      );
    }
    await service.flush();

    expect(await logFile.exists(), isTrue);
    expect(await rotatedFile.exists(), isTrue);
    expect(await logFile.length(), lessThanOrEqualTo(500));
    await service.dispose();

    // Reloading reads both rotated and active files.
    final reloaded = AppLogService(logFile: logFile, maxEntries: 100);
    await reloaded.initialize();
    expect(reloaded.entries.length, greaterThanOrEqualTo(3));
    expect(reloaded.entries.last.metadata['messageId'], 'msg-5');
    await reloaded.dispose();
  });

  test(
    'redacts sensitive cryptographic and message content metadata keys',
    () async {
      final logFile = File(p.join(tempDir.path, 'offlink_app_logs.jsonl'));
      final service = AppLogService(logFile: logFile);
      await service.initialize();

      service.info(
        AppLogCategory.messaging,
        'packet_received',
        'Packet metadata only',
        metadata: {
          'messageId': 'm-123',
          'privateKey': 'super-secret-privkey',
          'sessionKey': 'secret-session-key',
          'decryptedContent': 'hello secret world',
          'payload': '{"ciphertext":"abc"}',
          'sharedSecret': 'xyz',
        },
      );
      await service.flush();

      final entry = service.entries.single;
      expect(entry.metadata['messageId'], 'm-123');
      expect(entry.metadata['privateKey'], '[REDACTED]');
      expect(entry.metadata['sessionKey'], '[REDACTED]');
      expect(entry.metadata['decryptedContent'], '[REDACTED]');
      expect(entry.metadata['payload'], '[REDACTED]');
      expect(entry.metadata['sharedSecret'], '[REDACTED]');

      final rawDisk = await logFile.readAsString();
      expect(rawDisk.contains('super-secret-privkey'), isFalse);
      expect(rawDisk.contains('secret-session-key'), isFalse);
      expect(rawDisk.contains('hello secret world'), isFalse);

      await service.dispose();
    },
  );

  test('clear removes in-memory and on-disk logs', () async {
    final logFile = File(p.join(tempDir.path, 'offlink_app_logs.jsonl'));
    final service = AppLogService(logFile: logFile);
    await service.initialize();

    service.warning(AppLogCategory.system, 'warn_test', 'Temporary warning');
    await service.flush();
    expect(service.entries.length, 1);
    expect(await logFile.exists(), isTrue);

    await service.clear();
    expect(service.entries, isEmpty);
    expect(await logFile.exists(), isFalse);
    await service.dispose();
  });
}
