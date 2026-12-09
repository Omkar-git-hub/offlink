import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

/// Link-layer framing, chunking, and bounded reassembly for Offlink BLE packets.
///
/// Small packets (`<= maxPayloadBytes`) that begin with JSON `{` (`0x7B`) are
/// sent unchunked with zero framing overhead for backward compatibility.
/// Larger packets are split using a 15-byte binary header:
/// - `0..1`: Magic `0x4F, 0x4C` (`'OL'`)
/// - `2`: Framing version `0x01`
/// - `3..10`: 64-bit random `transferId`
/// - `11..12`: `chunkIndex` (`uint16` big-endian)
/// - `13..14`: `totalChunks` (`uint16` big-endian)
/// - `15..`: Chunk payload slice
class BleFramingConstants {
  const BleFramingConstants._();

  static const int magic0 = 0x4F; // 'O'
  static const int magic1 = 0x4C; // 'L'
  static const int version = 0x01;
  static const int jsonOpenBrace = 0x7B; // '{'

  static const int headerSize = 15;
  static const int minAttMtu = 23;
  static const int maxAttMtu = 512;
  static const int attHeaderBytes = 3;

  /// Minimum safe ATT payload (`23 - 3 = 20` bytes).
  static const int minPayloadBytes = minAttMtu - attHeaderBytes;

  /// Maximum ATT payload supported by Android/FBP (`512 - 3 = 509` bytes).
  static const int maxAttPayloadBytes = maxAttMtu - attHeaderBytes;

  /// Maximum encoded `OfflinkPacket` size (16 KB).
  static const int maxPacketBytes = 16384;

  /// Maximum chunks per transfer (`ceil(16384 / 5) = 3277 <= 3280`).
  static const int maxChunksPerTransfer = 3280;

  static const int maxConcurrentAssembliesPerSource = 8;
  static const int maxTotalConcurrentAssemblies = 16;

  /// Maximum aggregate buffered reassembly bytes across all sources (256 KB).
  static const int maxAggregateReassemblyMemory = 262144;

  static const int maxCompletedTransferIdsPerSource = 64;

  static const Duration inactivityTimeout = Duration(seconds: 10);
  static const Duration perChunkBudget = Duration(milliseconds: 150);
  static const Duration minHardLifetime = Duration(seconds: 15);
  static const Duration maxHardLifetime = Duration(seconds: 180);

  /// Computes safe ATT payload size from negotiated [mtu].
  static int maxPayloadForMtu(int mtu) {
    final clampedMtu = max(minAttMtu, min(mtu, maxAttMtu));
    return clampedMtu - attHeaderBytes;
  }

  /// Computes hard upper bound lifetime for an assembly with [totalChunks].
  static Duration computeHardLifetime(int totalChunks) {
    final computedMs = totalChunks * perChunkBudget.inMilliseconds;
    final clampedMs = max(
      minHardLifetime.inMilliseconds,
      min(computedMs, maxHardLifetime.inMilliseconds),
    );
    return Duration(milliseconds: clampedMs);
  }
}

class BlePacketChunker {
  BlePacketChunker({Random? random}) : _random = random ?? Random.secure();

  final Random _random;

  /// Splits [packetBytes] into BLE-sized frames bounded by [maxPayloadBytes].
  ///
  /// Preserves the unchunked JSON fast path when `packetBytes.length <=
  /// effectiveMaxPayload` and `packetBytes[0] == 0x7B`.
  List<Uint8List> chunk(
    Uint8List packetBytes, {
    required int maxPayloadBytes,
    Uint8List? transferIdOverride,
  }) {
    if (packetBytes.isEmpty) {
      throw ArgumentError.value(
        packetBytes,
        'packetBytes',
        'Packet bytes must not be empty.',
      );
    }
    if (packetBytes.length > BleFramingConstants.maxPacketBytes) {
      throw ArgumentError.value(
        packetBytes.length,
        'packetBytes.length',
        'Packet exceeds maximum allowed size of '
            '${BleFramingConstants.maxPacketBytes} bytes.',
      );
    }

    final effectiveMaxPayload = max(
      BleFramingConstants.minPayloadBytes,
      min(maxPayloadBytes, BleFramingConstants.maxAttPayloadBytes),
    );

    if (packetBytes.length <= effectiveMaxPayload &&
        packetBytes[0] == BleFramingConstants.jsonOpenBrace) {
      return <Uint8List>[packetBytes];
    }

    final chunkDataCapacity =
        effectiveMaxPayload - BleFramingConstants.headerSize;
    final totalChunks =
        (packetBytes.length + chunkDataCapacity - 1) ~/ chunkDataCapacity;

    if (totalChunks > BleFramingConstants.maxChunksPerTransfer) {
      throw StateError(
        'Chunk count $totalChunks exceeds maxChunksPerTransfer '
        '(${BleFramingConstants.maxChunksPerTransfer}).',
      );
    }

    final transferId = _generateTransferId(transferIdOverride);
    final frames = <Uint8List>[];

    for (var i = 0; i < totalChunks; i++) {
      final start = i * chunkDataCapacity;
      final end = min(start + chunkDataCapacity, packetBytes.length);
      final sliceLen = end - start;

      final frame = Uint8List(BleFramingConstants.headerSize + sliceLen);
      frame[0] = BleFramingConstants.magic0;
      frame[1] = BleFramingConstants.magic1;
      frame[2] = BleFramingConstants.version;
      frame.setRange(3, 11, transferId);
      frame[11] = (i >> 8) & 0xFF;
      frame[12] = i & 0xFF;
      frame[13] = (totalChunks >> 8) & 0xFF;
      frame[14] = totalChunks & 0xFF;
      frame.setRange(
        BleFramingConstants.headerSize,
        frame.length,
        packetBytes,
        start,
      );

      frames.add(frame);
    }

    return frames;
  }

  Uint8List _generateTransferId(Uint8List? override) {
    if (override != null) {
      if (override.length != 8) {
        throw ArgumentError.value(
          override.length,
          'transferIdOverride',
          'Transfer ID must be exactly 8 bytes.',
        );
      }
      return override;
    }
    final bytes = Uint8List(8);
    for (var i = 0; i < 8; i++) {
      bytes[i] = _random.nextInt(256);
    }
    return bytes;
  }
}

class _ActiveAssembly {
  _ActiveAssembly({
    required this.sourceKey,
    required this.transferIdHex,
    required this.totalChunks,
    required this.createdAt,
    required this.hardDeadline,
  }) : chunks = List<Uint8List?>.filled(totalChunks, null),
       lastNewChunkAt = createdAt;

  final String sourceKey;
  final String transferIdHex;
  final int totalChunks;
  final DateTime createdAt;
  final DateTime hardDeadline;
  final List<Uint8List?> chunks;

  DateTime lastNewChunkAt;
  int receivedCount = 0;
  int accumulatedBytes = 0;
}

class BlePacketReassembler {
  BlePacketReassembler({
    DateTime Function()? clock,
    this.cleanupInterval = const Duration(seconds: 2),
  }) : _clock = clock ?? (() => DateTime.now().toUtc());

  final DateTime Function() _clock;
  final Duration cleanupInterval;

  /// Ordered by insertion/creation for deterministic oldest-eviction.
  final LinkedHashMap<String, _ActiveAssembly> _assemblies =
      LinkedHashMap<String, _ActiveAssembly>();
  final Map<String, Queue<String>> _completedIdsBySource =
      <String, Queue<String>>{};

  int _totalBufferedBytes = 0;
  Timer? _cleanupTimer;
  bool _disposed = false;

  int get activeAssemblyCount => _assemblies.length;
  int get totalBufferedBytes => _totalBufferedBytes;
  bool get isCleanupTimerRunning => _cleanupTimer != null;

  int activeAssemblyCountForSource(String sourceKey) =>
      _assemblies.values.where((a) => a.sourceKey == sourceKey).length;

  /// Ingests a raw BLE [frame] from [sourceKey].
  ///
  /// Returns complete reassembled `OfflinkPacket` bytes when ready, or `null`
  /// if more chunks are needed or the frame was malformed/duplicate/oversized.
  Uint8List? ingest(String sourceKey, Uint8List frame) {
    if (_disposed || frame.isEmpty) {
      return null;
    }

    // Unchunked JSON fast path (legacy & small packets).
    if (frame[0] == BleFramingConstants.jsonOpenBrace) {
      if (frame.length > BleFramingConstants.maxPacketBytes) {
        return null;
      }
      return frame;
    }

    // Minimum chunked frame: 15-byte header + at least 1 payload byte.
    if (frame.length < BleFramingConstants.headerSize + 1) {
      return null;
    }
    if (frame[0] != BleFramingConstants.magic0 ||
        frame[1] != BleFramingConstants.magic1 ||
        frame[2] != BleFramingConstants.version) {
      return null;
    }

    final chunkIndex = (frame[11] << 8) | frame[12];
    final totalChunks = (frame[13] << 8) | frame[14];

    if (totalChunks < 1 ||
        totalChunks > BleFramingConstants.maxChunksPerTransfer ||
        chunkIndex >= totalChunks) {
      return null;
    }

    final now = _clock();
    purgeExpired();

    final transferIdHex = _bytesToHex(frame, 3, 11);
    final completedForSource = _completedIdsBySource[sourceKey];
    if (completedForSource != null &&
        completedForSource.contains(transferIdHex)) {
      return null;
    }

    final assemblyKey = '$sourceKey|$transferIdHex';
    var assembly = _assemblies[assemblyKey];

    final payloadLen = frame.length - BleFramingConstants.headerSize;
    if (payloadLen <= 0 || payloadLen > BleFramingConstants.maxPacketBytes) {
      return null;
    }

    if (assembly == null) {
      // Enforce aggregate and per-source assembly count caps before allocating.
      while (_assemblies.length >=
          BleFramingConstants.maxTotalConcurrentAssemblies) {
        _evictOldest();
      }
      while (activeAssemblyCountForSource(sourceKey) >=
          BleFramingConstants.maxConcurrentAssembliesPerSource) {
        if (!_evictOldestForSource(sourceKey)) {
          break;
        }
      }

      if (_totalBufferedBytes + payloadLen >
          BleFramingConstants.maxAggregateReassemblyMemory) {
        return null;
      }

      final hardLifetime = BleFramingConstants.computeHardLifetime(totalChunks);
      assembly = _ActiveAssembly(
        sourceKey: sourceKey,
        transferIdHex: transferIdHex,
        totalChunks: totalChunks,
        createdAt: now,
        hardDeadline: now.add(hardLifetime),
      );
      _assemblies[assemblyKey] = assembly;
      _ensureCleanupTimer();
    } else {
      if (assembly.totalChunks != totalChunks) {
        return null;
      }
      // Duplicate chunk: ignore idempotently WITHOUT extending lastNewChunkAt.
      if (assembly.chunks[chunkIndex] != null) {
        return null;
      }
    }

    if (assembly.accumulatedBytes + payloadLen >
            BleFramingConstants.maxPacketBytes ||
        _totalBufferedBytes + payloadLen >
            BleFramingConstants.maxAggregateReassemblyMemory) {
      _removeAssembly(assemblyKey);
      return null;
    }

    final slice = Uint8List.fromList(
      frame.sublist(BleFramingConstants.headerSize),
    );
    assembly.chunks[chunkIndex] = slice;
    assembly.receivedCount++;
    assembly.accumulatedBytes += payloadLen;
    _totalBufferedBytes += payloadLen;
    assembly.lastNewChunkAt = now;

    if (assembly.receivedCount < assembly.totalChunks) {
      return null;
    }

    final result = Uint8List(assembly.accumulatedBytes);
    var offset = 0;
    for (final chunk in assembly.chunks) {
      if (chunk == null) {
        _removeAssembly(assemblyKey);
        return null;
      }
      result.setRange(offset, offset + chunk.length, chunk);
      offset += chunk.length;
    }

    _removeAssembly(assemblyKey);
    _recordCompleted(sourceKey, transferIdHex);
    return result;
  }

  /// Purges assemblies exceeding the 10s inactivity timeout or their hard
  /// size-dependent lifetime.
  int purgeExpired() {
    if (_assemblies.isEmpty) {
      _stopCleanupTimer();
      return 0;
    }

    final now = _clock();
    final expiredKeys = <String>[];

    for (final entry in _assemblies.entries) {
      final assembly = entry.value;
      final inactiveExpired =
          now.difference(assembly.lastNewChunkAt) >
          BleFramingConstants.inactivityTimeout;
      final hardExpired = now.isAfter(assembly.hardDeadline);
      if (inactiveExpired || hardExpired) {
        expiredKeys.add(entry.key);
      }
    }

    for (final key in expiredKeys) {
      _removeAssembly(key);
    }

    return expiredKeys.length;
  }

  /// Clears all buffered assemblies and completed IDs for [sourceKey].
  void clearSource(String sourceKey) {
    final keysToRemove = _assemblies.entries
        .where((e) => e.value.sourceKey == sourceKey)
        .map((e) => e.key)
        .toList();
    for (final key in keysToRemove) {
      _removeAssembly(key);
    }
    _completedIdsBySource.remove(sourceKey);
  }

  void dispose() {
    _disposed = true;
    _stopCleanupTimer();
    _assemblies.clear();
    _completedIdsBySource.clear();
    _totalBufferedBytes = 0;
  }

  void _removeAssembly(String key) {
    final removed = _assemblies.remove(key);
    if (removed != null) {
      _totalBufferedBytes = max(
        0,
        _totalBufferedBytes - removed.accumulatedBytes,
      );
    }
    if (_assemblies.isEmpty) {
      _stopCleanupTimer();
    }
  }

  void _evictOldest() {
    if (_assemblies.isEmpty) return;
    _removeAssembly(_assemblies.keys.first);
  }

  bool _evictOldestForSource(String sourceKey) {
    for (final entry in _assemblies.entries) {
      if (entry.value.sourceKey == sourceKey) {
        _removeAssembly(entry.key);
        return true;
      }
    }
    return false;
  }

  void _recordCompleted(String sourceKey, String transferIdHex) {
    final queue = _completedIdsBySource.putIfAbsent(
      sourceKey,
      () => Queue<String>(),
    );
    queue.addLast(transferIdHex);
    while (queue.length >
        BleFramingConstants.maxCompletedTransferIdsPerSource) {
      queue.removeFirst();
    }
  }

  void _ensureCleanupTimer() {
    if (_disposed || _cleanupTimer != null) return;
    _cleanupTimer = Timer.periodic(cleanupInterval, (_) => purgeExpired());
  }

  void _stopCleanupTimer() {
    _cleanupTimer?.cancel();
    _cleanupTimer = null;
  }

  static String _bytesToHex(Uint8List bytes, int start, int end) {
    final buffer = StringBuffer();
    for (var i = start; i < end; i++) {
      buffer.write(bytes[i].toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }
}
