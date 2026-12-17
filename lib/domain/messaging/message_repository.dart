import 'chat_message.dart';

/// Abstract repository contract for persisting and retrieving chat messages.
abstract class MessageRepository {
  /// Persists a new [message] linked to [conversationId].
  Future<void> saveMessage(
    ChatMessage message, {
    required String conversationId,
  });

  /// Retrieves messages for [conversationId] ordered chronologically.
  Future<List<ChatMessage>> getMessagesForConversation(
    String conversationId, {
    int limit = 100,
    int offset = 0,
  });

  /// Updates the delivery [status] of an existing message by its [messageId].
  Future<void> updateMessageStatus(String messageId, ChatMessageStatus status);

  /// Streams list of messages for [conversationId] ordered chronologically.
  Stream<List<ChatMessage>> watchMessagesForConversation(String conversationId);

  /// Deletes all messages in a conversation.
  Future<void> deleteMessagesForConversation(String conversationId);

  /// Retrieves pending outgoing messages awaiting delivery confirmation.
  Future<List<ChatMessage>> getPendingMessages({int limit = 50}) =>
      Future.value(const []);

  /// Retrieves a message by its unique [messageId].
  Future<ChatMessage?> getMessageById(String messageId) => Future.value(null);

  /// Marks unacknowledged outgoing messages older than [maxAge] as failed.
  Future<int> pruneExpiredMessages({
    Duration maxAge = const Duration(hours: 24),
  }) => Future.value(0);

  /// Retrieves messages across all conversations ordered newest first.
  Future<List<ChatMessage>> getAllMessages({int limit = 200, int offset = 0}) =>
      Future.value(const []);

  /// Streams messages across all conversations ordered newest first.
  Stream<List<ChatMessage>> watchAllMessages({int limit = 200}) =>
      Stream.value(const []);
}
