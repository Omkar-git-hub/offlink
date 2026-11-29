import 'dart:convert';

/// Payload for initiating an Offlink peer-to-peer connection request.
class ConnectionRequestPayload {
  const ConnectionRequestPayload({
    required this.requestId,
    required this.senderNodeId,
    required this.senderUsername,
    required this.senderIdentityPublicKey,
    required this.timestamp,
  });

  /// Unique identifier for this connection request.
  final String requestId;

  /// Cryptographic Node ID of the initiating peer.
  final String senderNodeId;

  /// Display username of the initiating peer.
  final String senderUsername;

  /// Hex-encoded Ed25519 identity public key of the initiating peer.
  final String senderIdentityPublicKey;

  /// UTC timestamp when the request was initiated.
  final DateTime timestamp;

  Map<String, dynamic> toMap() {
    return {
      'requestId': requestId,
      'senderNodeId': senderNodeId,
      'senderUsername': senderUsername,
      'senderIdentityPublicKey': senderIdentityPublicKey,
      'timestamp': timestamp.toUtc().toIso8601String(),
    };
  }

  String encode() => jsonEncode(toMap());

  factory ConnectionRequestPayload.fromMap(Map<String, dynamic> map) {
    if (!map.containsKey('requestId') ||
        !map.containsKey('senderNodeId') ||
        !map.containsKey('senderUsername') ||
        !map.containsKey('senderIdentityPublicKey') ||
        !map.containsKey('timestamp')) {
      throw const FormatException(
        'Missing required fields for ConnectionRequestPayload.',
      );
    }

    return ConnectionRequestPayload(
      requestId: map['requestId'] as String,
      senderNodeId: map['senderNodeId'] as String,
      senderUsername: map['senderUsername'] as String,
      senderIdentityPublicKey: map['senderIdentityPublicKey'] as String,
      timestamp: DateTime.parse(map['timestamp'] as String).toUtc(),
    );
  }

  factory ConnectionRequestPayload.decode(String encoded) {
    final decoded = jsonDecode(encoded);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException(
        'ConnectionRequestPayload must be a JSON object.',
      );
    }
    return ConnectionRequestPayload.fromMap(decoded);
  }
}

/// Payload for responding to an Offlink peer-to-peer connection request.
class ConnectionResponsePayload {
  const ConnectionResponsePayload({
    required this.requestId,
    required this.responderNodeId,
    required this.responderUsername,
    required this.responderIdentityPublicKey,
    required this.accepted,
    this.reason,
    required this.timestamp,
  });

  /// Matching identifier of the corresponding connection request.
  final String requestId;

  /// Cryptographic Node ID of the responding peer.
  final String responderNodeId;

  /// Display username of the responding peer.
  final String responderUsername;

  /// Hex-encoded Ed25519 identity public key of the responding peer.
  final String responderIdentityPublicKey;

  /// Whether the connection request was accepted (true) or rejected (false).
  final bool accepted;

  /// Optional explanatory message or rejection reason.
  final String? reason;

  /// UTC timestamp when the response was generated.
  final DateTime timestamp;

  Map<String, dynamic> toMap() {
    return {
      'requestId': requestId,
      'responderNodeId': responderNodeId,
      'responderUsername': responderUsername,
      'responderIdentityPublicKey': responderIdentityPublicKey,
      'accepted': accepted,
      if (reason != null) 'reason': reason,
      'timestamp': timestamp.toUtc().toIso8601String(),
    };
  }

  String encode() => jsonEncode(toMap());

  factory ConnectionResponsePayload.fromMap(Map<String, dynamic> map) {
    if (!map.containsKey('requestId') ||
        !map.containsKey('responderNodeId') ||
        !map.containsKey('responderUsername') ||
        !map.containsKey('responderIdentityPublicKey') ||
        !map.containsKey('accepted') ||
        !map.containsKey('timestamp')) {
      throw const FormatException(
        'Missing required fields for ConnectionResponsePayload.',
      );
    }

    return ConnectionResponsePayload(
      requestId: map['requestId'] as String,
      responderNodeId: map['responderNodeId'] as String,
      responderUsername: map['responderUsername'] as String,
      responderIdentityPublicKey: map['responderIdentityPublicKey'] as String,
      accepted: map['accepted'] as bool,
      reason: map['reason'] as String?,
      timestamp: DateTime.parse(map['timestamp'] as String).toUtc(),
    );
  }

  factory ConnectionResponsePayload.decode(String encoded) {
    final decoded = jsonDecode(encoded);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException(
        'ConnectionResponsePayload must be a JSON object.',
      );
    }
    return ConnectionResponsePayload.fromMap(decoded);
  }
}
