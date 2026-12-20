import 'ble_models.dart';

/// Pure reconciliation helpers ensuring one physical device is represented by
/// at most one [BlePeer] entry in discovery and UI peer lists.
class BlePeerReconciler {
  const BlePeerReconciler._();

  static bool _hasUsableUsername(String? username) {
    if (username == null) return false;
    final trimmed = username.trim();
    if (trimmed.isEmpty) return false;
    final lower = trimmed.toLowerCase();
    return lower != 'offlink user' && !lower.startsWith('peer ');
  }

  /// Returns `true` when [a] and [b] represent the same physical device.
  static bool isSameDevice(
    BlePeer a,
    BlePeer b, {
    String? Function(String peerId)? resolveNodeId,
  }) {
    if (a.peerId == b.peerId) {
      return true;
    }

    final aNodeId = a.nodeId ?? resolveNodeId?.call(a.peerId);
    final bNodeId = b.nodeId ?? resolveNodeId?.call(b.peerId);
    if (aNodeId != null &&
        aNodeId.isNotEmpty &&
        bNodeId != null &&
        bNodeId.isNotEmpty &&
        aNodeId == bNodeId) {
      return true;
    }

    // Match cross-referenced synthetic nodeId entries (peerId == nodeId).
    if (aNodeId != null && aNodeId.isNotEmpty && aNodeId == b.peerId) {
      return true;
    }
    if (bNodeId != null && bNodeId.isNotEmpty && bNodeId == a.peerId) {
      return true;
    }

    if (_hasUsableUsername(a.username) &&
        _hasUsableUsername(b.username) &&
        a.username!.trim().toLowerCase() == b.username!.trim().toLowerCase()) {
      final aModel = a.deviceModel?.trim().toLowerCase();
      final bModel = b.deviceModel?.trim().toLowerCase();
      if (aModel != null &&
          aModel.isNotEmpty &&
          bModel != null &&
          bModel.isNotEmpty &&
          aModel != bModel) {
        return false;
      }
      return true;
    }

    return false;
  }

  /// Merges [incoming] metadata onto [existing], optionally replacing `peerId`
  /// when [preferIncomingPeerId] is `true` (e.g. when [existing] is not
  /// actively connected and a new BLE address was discovered).
  static BlePeer merge(
    BlePeer existing,
    BlePeer incoming, {
    bool preferIncomingPeerId = false,
  }) {
    final effectiveUsername = _hasUsableUsername(incoming.username)
        ? incoming.username
        : existing.username;
    final effectiveDisplayName = _hasUsableUsername(incoming.username)
        ? incoming.displayName
        : (_hasUsableUsername(existing.username)
              ? existing.displayName
              : (incoming.displayName.isNotEmpty
                    ? incoming.displayName
                    : existing.displayName));

    return BlePeer(
      peerId: preferIncomingPeerId ? incoming.peerId : existing.peerId,
      displayName: effectiveDisplayName,
      deviceModel: incoming.deviceModel ?? existing.deviceModel,
      username: effectiveUsername,
      signalStrength: incoming.signalStrength ?? existing.signalStrength,
      nodeId: incoming.nodeId ?? existing.nodeId,
    );
  }

  /// Inserts or reconciles [incoming] into [peers] in-place so that at most
  /// one entry exists for the same physical device.
  ///
  /// Returns the index of the reconciled entry.
  static int upsert(
    List<BlePeer> peers,
    BlePeer incoming, {
    bool Function(String peerId)? isPeerActive,
    String? Function(String peerId)? resolveNodeId,
  }) {
    final matchIndices = <int>[];
    for (var i = 0; i < peers.length; i++) {
      if (isSameDevice(peers[i], incoming, resolveNodeId: resolveNodeId)) {
        matchIndices.add(i);
      }
    }

    if (matchIndices.isEmpty) {
      peers.add(incoming);
      return peers.length - 1;
    }

    // Prefer keeping an actively connected/connecting entry as primary;
    // otherwise keep the first matching entry.
    var primaryIdx = matchIndices.first;
    if (isPeerActive != null) {
      for (final idx in matchIndices) {
        if (isPeerActive(peers[idx].peerId)) {
          primaryIdx = idx;
          break;
        }
      }
    }

    var merged = peers[primaryIdx];
    for (final idx in matchIndices) {
      if (idx != primaryIdx) {
        merged = merge(merged, peers[idx]);
      }
    }

    final primaryActive = isPeerActive?.call(merged.peerId) ?? false;
    final incomingIsPhysicalMac =
        incoming.nodeId == null || incoming.peerId != incoming.nodeId;
    final mergedIsSyntheticNodeEntry =
        merged.nodeId != null && merged.peerId == merged.nodeId;

    final preferIncomingPeerId =
        !primaryActive &&
        (incoming.peerId == merged.peerId ||
            incomingIsPhysicalMac ||
            mergedIsSyntheticNodeEntry);

    peers[primaryIdx] = merge(
      merged,
      incoming,
      preferIncomingPeerId: preferIncomingPeerId,
    );

    // Remove any remaining duplicates in reverse index order.
    for (var i = matchIndices.length - 1; i >= 0; i--) {
      final idx = matchIndices[i];
      if (idx != primaryIdx) {
        peers.removeAt(idx);
        if (idx < primaryIdx) {
          primaryIdx--;
        }
      }
    }

    return primaryIdx;
  }
}
