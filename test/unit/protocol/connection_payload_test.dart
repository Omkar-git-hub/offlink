import 'package:flutter_test/flutter_test.dart';
import 'package:offlink/domain/protocol/connection_payload.dart';

void main() {
  group('ConnectionRequestPayload', () {
    test('encodes and decodes accurately', () {
      final now = DateTime.now().toUtc();
      final payload = ConnectionRequestPayload(
        requestId: 'req-12345',
        senderNodeId: 'node-alice-123',
        senderUsername: 'Alice',
        senderIdentityPublicKey: 'abcdef0123456789abcdef0123456789',
        timestamp: now,
      );

      final encoded = payload.encode();
      final decoded = ConnectionRequestPayload.decode(encoded);

      expect(decoded.requestId, equals('req-12345'));
      expect(decoded.senderNodeId, equals('node-alice-123'));
      expect(decoded.senderUsername, equals('Alice'));
      expect(
        decoded.senderIdentityPublicKey,
        equals('abcdef0123456789abcdef0123456789'),
      );
      expect(
        decoded.timestamp.toIso8601String(),
        equals(now.toIso8601String()),
      );
    });

    test('throws FormatException on missing fields', () {
      const invalidJson = '{"requestId": "req-1"}';
      expect(
        () => ConnectionRequestPayload.decode(invalidJson),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('ConnectionResponsePayload', () {
    test('encodes and decodes accepted response accurately', () {
      final now = DateTime.now().toUtc();
      final payload = ConnectionResponsePayload(
        requestId: 'req-12345',
        responderNodeId: 'node-bob-456',
        responderUsername: 'Bob',
        responderIdentityPublicKey: '9876543210fedcba9876543210fedcba',
        accepted: true,
        timestamp: now,
      );

      final encoded = payload.encode();
      final decoded = ConnectionResponsePayload.decode(encoded);

      expect(decoded.requestId, equals('req-12345'));
      expect(decoded.responderNodeId, equals('node-bob-456'));
      expect(decoded.responderUsername, equals('Bob'));
      expect(
        decoded.responderIdentityPublicKey,
        equals('9876543210fedcba9876543210fedcba'),
      );
      expect(decoded.accepted, isTrue);
      expect(decoded.reason, isNull);
      expect(
        decoded.timestamp.toIso8601String(),
        equals(now.toIso8601String()),
      );
    });

    test('encodes and decodes rejected response with reason', () {
      final now = DateTime.now().toUtc();
      final payload = ConnectionResponsePayload(
        requestId: 'req-12345',
        responderNodeId: 'node-bob-456',
        responderUsername: 'Bob',
        responderIdentityPublicKey: '9876543210fedcba9876543210fedcba',
        accepted: false,
        reason: 'User declined connection',
        timestamp: now,
      );

      final encoded = payload.encode();
      final decoded = ConnectionResponsePayload.decode(encoded);

      expect(decoded.accepted, isFalse);
      expect(decoded.reason, equals('User declined connection'));
    });

    test('throws FormatException on missing fields', () {
      const invalidJson = '{"requestId": "req-1"}';
      expect(
        () => ConnectionResponsePayload.decode(invalidJson),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
