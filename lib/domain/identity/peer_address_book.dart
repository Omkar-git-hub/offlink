// ignore_for_file: prefer_initializing_formals

import 'dart:async';

/// An entry in the [PeerAddressBook] mapping a transport identifier (e.g. BLE MAC / peerId)
/// to an authenticated cryptographic [nodeId], display username, and public key.
class PeerAddressEntry {
  const PeerAddressEntry({
    required this.peerId,
    required this.nodeId,
    this.username,
    this.publicKey,
    required this.lastSeen,
  });

  /// The transport-layer peer identifier (e.g. BLE address or peripheral ID).
  final String peerId;

  /// The application-layer cryptographic Node ID (e.g. node-xxx).
  final String nodeId;

  /// The human-readable display username, if known.
  final String? username;

  /// The hex-encoded Ed25519 public key of the peer, if known.
  final String? publicKey;

  /// The timestamp of when this address mapping was last observed or validated.
  final DateTime lastSeen;

  PeerAddressEntry copyWith({
    String? peerId,
    String? nodeId,
    String? username,
    String? publicKey,
    DateTime? lastSeen,
  }) {
    return PeerAddressEntry(
      peerId: peerId ?? this.peerId,
      nodeId: nodeId ?? this.nodeId,
      username: username ?? this.username,
      publicKey: publicKey ?? this.publicKey,
      lastSeen: lastSeen ?? this.lastSeen,
    );
  }
}

/// Authoritative address book and identity-transport resolution registry for Offlink.
///
/// Bridges the fundamental gap between physical transport identifiers (BLE MAC / peerId)
/// and cryptographic application identifiers (Node ID / Ed25519 identity).
class PeerAddressBook {
  PeerAddressBook({String? localNodeId, String? localPeerId})
    : _localNodeId = localNodeId,
      _localPeerId = localPeerId;

  String? _localNodeId;
  String? _localPeerId;

  final Map<String, PeerAddressEntry> _byPeerId = {};
  final Map<String, String> _nodeIdToPeerId = {};

  final StreamController<PeerAddressEntry> _updatesController =
      StreamController<PeerAddressEntry>.broadcast();

  /// Stream of address book additions and updates.
  Stream<PeerAddressEntry> get updates => _updatesController.stream;

  /// Configure the local device's identities and aliases.
  void setLocalIdentity({required String localNodeId, String? localPeerId}) {
    _localNodeId = localNodeId;
    if (localPeerId != null && localPeerId.isNotEmpty) {
      _localPeerId = localPeerId;
    }
  }

  /// Whether an identifier represents the local node or broadcast address.
  bool isLocal(String identifier) {
    if (identifier == '*' || identifier.isEmpty) {
      return true;
    }
    if (_localNodeId != null && identifier == _localNodeId) {
      return true;
    }
    if (_localPeerId != null && identifier == _localPeerId) {
      return true;
    }
    return false;
  }

  /// Register or update a mapping between a physical [peerId] and a cryptographic [nodeId].
  void registerPeer({
    required String peerId,
    required String nodeId,
    String? username,
    String? publicKey,
  }) {
    final now = DateTime.now().toUtc();
    final existing = _byPeerId[peerId];

    final updated = PeerAddressEntry(
      peerId: peerId,
      nodeId: nodeId,
      username: username ?? existing?.username,
      publicKey: publicKey ?? existing?.publicKey,
      lastSeen: now,
    );

    _byPeerId[peerId] = updated;
    _nodeIdToPeerId[nodeId] = peerId;

    _updatesController.add(updated);
  }

  /// Look up the cryptographic Node ID for a given physical [peerId].
  String? getNodeId(String peerId) {
    return _byPeerId[peerId]?.nodeId;
  }

  /// Look up the physical [peerId] for a given cryptographic [nodeId].
  String? getPeerId(String nodeId) {
    return _nodeIdToPeerId[nodeId];
  }

  /// Look up the display username for any identifier ([nodeId] or [peerId]).
  String? getUsername(String identifier) {
    final entry =
        _byPeerId[identifier] ??
        (_nodeIdToPeerId.containsKey(identifier)
            ? _byPeerId[_nodeIdToPeerId[identifier]!]
            : null);
    return entry?.username;
  }

  /// Look up the public key for any identifier ([nodeId] or [peerId]).
  String? getPublicKey(String identifier) {
    final entry =
        _byPeerId[identifier] ??
        (_nodeIdToPeerId.containsKey(identifier)
            ? _byPeerId[_nodeIdToPeerId[identifier]!]
            : null);
    return entry?.publicKey;
  }

  /// Resolve the physical transport [peerId] to send a packet to.
  ///
  /// If [identifier] is already a known [peerId], returns it directly.
  /// If [identifier] is a [nodeId], returns its mapped [peerId].
  /// Otherwise, falls back to [identifier].
  String resolveDestinationPeerId(String identifier) {
    if (_byPeerId.containsKey(identifier)) {
      return identifier;
    }
    final mappedPeerId = _nodeIdToPeerId[identifier];
    if (mappedPeerId != null) {
      return mappedPeerId;
    }
    return identifier;
  }

  /// Resolve the cryptographic [nodeId] from an identifier.
  ///
  /// If [identifier] is a known [peerId], returns its mapped [nodeId].
  /// Otherwise, returns [identifier].
  String resolveNodeId(String identifier) {
    final entry = _byPeerId[identifier];
    if (entry != null) {
      return entry.nodeId;
    }
    return identifier;
  }

  /// Remove an address mapping by [peerId] or [nodeId].
  void unregister(String identifier) {
    String? peerId;
    String? nodeId;

    if (_byPeerId.containsKey(identifier)) {
      peerId = identifier;
      nodeId = _byPeerId[identifier]?.nodeId;
    } else if (_nodeIdToPeerId.containsKey(identifier)) {
      nodeId = identifier;
      peerId = _nodeIdToPeerId[identifier];
    }

    if (peerId != null) {
      _byPeerId.remove(peerId);
    }
    if (nodeId != null) {
      _nodeIdToPeerId.remove(nodeId);
    }
  }

  /// List all currently known peer entries.
  List<PeerAddressEntry> get allEntries => _byPeerId.values.toList();

  /// Close resources.
  void dispose() {
    _updatesController.close();
  }
}
