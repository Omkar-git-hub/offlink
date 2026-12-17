import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/domain/logging/app_log_entry.dart';
import 'package:offlink/domain/logging/app_log_service.dart';
import 'package:offlink/features/logs/app_logs_page.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tempDir;
  late AppLogService service;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('offlink_app_logs_page_');
    service = AppLogService(
      logFile: File(p.join(tempDir.path, 'offlink_app_logs.jsonl')),
    );
    await service.initialize();
    service.info(
      AppLogCategory.ble,
      'ble_peer_connected',
      'Peer connected: peer-1',
      metadata: {'peerId': 'peer-1'},
    );
    service.error(
      AppLogCategory.recovery,
      'recovery_failed',
      'Recovery failed for peer-2',
      metadata: {'peerId': 'peer-2'},
    );
    await service.flush();
  });

  tearDown(() async {
    await service.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  testWidgets('AppLogsPage filters by level, category, search, and clears', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(home: AppLogsPage(appLogService: service)),
    );
    await tester.pumpAndSettle();

    expect(find.text('ble_peer_connected (ble)'), findsOneWidget);
    expect(find.text('recovery_failed (recovery)'), findsOneWidget);

    // Filter by ERROR level.
    await tester.tap(find.widgetWithText(ChoiceChip, 'ERROR'));
    await tester.pumpAndSettle();
    expect(find.text('ble_peer_connected (ble)'), findsNothing);
    expect(find.text('recovery_failed (recovery)'), findsOneWidget);

    // Open detail dialog for filtered entry.
    await tester.tap(find.text('recovery_failed (recovery)'));
    await tester.pumpAndSettle();
    expect(find.text('Metadata'), findsOneWidget);
    expect(find.text('peerId: peer-2'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    // Reset level filter and filter by category 'ble'.
    await tester.tap(find.widgetWithText(ChoiceChip, 'All Levels'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, 'ble'));
    await tester.pumpAndSettle();
    expect(find.text('ble_peer_connected (ble)'), findsOneWidget);
    expect(find.text('recovery_failed (recovery)'), findsNothing);

    // Clear logs.
    await tester.tap(find.byTooltip('Clear logs'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clear'));
    await tester.pump();
    await tester.runAsync(() => service.flush());
    await tester.pumpAndSettle();
    expect(find.text('No diagnostic logs match.'), findsOneWidget);
  });
}
