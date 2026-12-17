import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/data/database/drift_conversation_repository.dart';
import 'package:offlink/data/database/drift_group_repository.dart';
import 'package:offlink/data/database/drift_message_repository.dart';
import 'package:offlink/data/database/offlink_database.dart';
import 'package:offlink/domain/group/group.dart';
import 'package:offlink/domain/messaging/chat_message.dart';
import 'package:offlink/domain/messaging/conversation.dart';
import 'package:offlink/features/logs/chat_logs_page.dart';

void main() {
  late OfflinkDatabase db;
  late DriftMessageRepository messageRepo;
  late DriftConversationRepository convRepo;
  late DriftGroupRepository groupRepo;

  setUp(() async {
    db = OfflinkDatabase.forTesting(NativeDatabase.memory());
    messageRepo = DriftMessageRepository(db);
    convRepo = DriftConversationRepository(db);
    groupRepo = DriftGroupRepository(db);

    final now = DateTime.utc(2026, 12, 11, 12, 0, 0);
    await convRepo.upsertConversation(
      Conversation(
        id: 'peer-alice',
        peerNodeId: 'peer-alice',
        peerDisplayName: 'Alice',
        updatedAt: now,
      ),
    );
    await convRepo.upsertConversation(
      Conversation(
        id: 'group-grp1',
        peerNodeId: 'grp1',
        peerDisplayName: 'Mesh Team',
        updatedAt: now,
      ),
    );
    await groupRepo.createGroup(
      Group(
        id: 'grp1',
        name: 'Mesh Team',
        creatorNodeId: 'local-node',
        createdAt: now,
        updatedAt: now,
      ),
      const [],
    );

    await messageRepo.saveMessage(
      ChatMessage(
        id: 'm1',
        conversationId: 'peer-alice',
        senderNodeId: 'peer-alice',
        recipientNodeId: 'local-node',
        content: 'Incoming hello from Alice',
        timestamp: now,
        isOutgoing: false,
        status: ChatMessageStatus.delivered,
      ),
      conversationId: 'peer-alice',
    );
    await messageRepo.saveMessage(
      ChatMessage(
        id: 'm2',
        conversationId: 'group-grp1',
        senderNodeId: 'local-node',
        recipientNodeId: 'grp1',
        content: 'Failed group ping',
        timestamp: now.add(const Duration(seconds: 10)),
        isOutgoing: true,
        status: ChatMessageStatus.failed,
      ),
      conversationId: 'group-grp1',
    );
  });

  tearDown(() async {
    await db.close();
  });

  testWidgets('ChatLogsPage displays, filters, searches, and shows details', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ChatLogsPage(
          messageRepository: messageRepo,
          conversationRepository: convRepo,
          groupRepository: groupRepo,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Incoming hello from Alice'), findsOneWidget);
    expect(find.text('Failed group ping'), findsOneWidget);

    // Filter by Group.
    await tester.tap(find.text('Group'));
    await tester.pumpAndSettle();
    expect(find.text('Incoming hello from Alice'), findsNothing);
    expect(find.text('Failed group ping'), findsOneWidget);

    // Filter by Failed.
    await tester.tap(find.text('Failed'));
    await tester.pumpAndSettle();
    expect(find.text('Incoming hello from Alice'), findsNothing);
    expect(find.text('Failed group ping'), findsOneWidget);

    // Filter back to All and search.
    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Alice');
    await tester.pumpAndSettle();
    expect(find.text('Incoming hello from Alice'), findsOneWidget);
    expect(find.text('Failed group ping'), findsNothing);

    // Tap entry to open detail dialog.
    await tester.tap(find.text('Incoming hello from Alice'));
    await tester.pumpAndSettle();
    expect(find.text('Chat Log Details'), findsOneWidget);
    expect(find.text('m1'), findsOneWidget);
    expect(db.schemaVersion, 4);

    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });
}
