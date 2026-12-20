// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import '../domain/protocol/offlink_message_type.dart';
import '../domain/protocol/offlink_packet.dart';
import '../domain/protocol/packet_codec.dart';
import '../domain/protocol/packet_transport.dart';
import 'ble_packet_channel.dart';
import 'ble_packet_framer.dart';
import 'ble_peripheral_packet_channel.dart';
import 'flutter_blue_plus_device_connection.dart';

class _QueuedTransfer {
  _QueuedTransfer(this.frames) : completer = Completer<void>();

  final List<Uint8List> frames;
  final Completer<void> completer;
  int _nextIndex = 0;

  bool get isDone => _nextIndex >= frames.length;

  Uint8List nextFrame() => frames[_nextIndex++];
}

/// Two-priority per-link frame scheduler that interleaves High-priority
/// control/ACK frames between chunks of Normal-priority data transfers while
/// preserving per-transfer chunk order and bounding consecutive High frames
/// to 4 to prevent data starvation.
class _LinkSendScheduler {
  _LinkSendScheduler({
    required Future<void> Function(Uint8List frame) sendFrame,
    required bool Function() isLinkReady,
  }) : _sendFrame = sendFrame,
       _isLinkReady = isLinkReady;

  static const int maxConsecutiveHigh = 4;

  final Future<void> Function(Uint8List frame) _sendFrame;
  final bool Function() _isLinkReady;

  final Queue<_QueuedTransfer> _highQueue = Queue<_QueuedTransfer>();
  final Queue<_QueuedTransfer> _normalQueue = Queue<_QueuedTransfer>();

  bool _draining = false;
  bool _aborted = false;
  int _consecutiveHigh = 0;

  Future<void> enqueue(List<Uint8List> frames, {required bool highPriority}) {
    if (_aborted) {
      return Future<void>.error(
        StateError('Link send scheduler has been aborted.'),
      );
    }
    final transfer = _QueuedTransfer(frames);
    if (highPriority) {
      _highQueue.addLast(transfer);
    } else {
      _normalQueue.addLast(transfer);
    }
    if (!_draining) {
      unawaited(_drain());
    }
    return transfer.completer.future;
  }

  Future<void> _drain() async {
    _draining = true;
    try {
      while (!_aborted && (_highQueue.isNotEmpty || _normalQueue.isNotEmpty)) {
        final useHigh =
            _highQueue.isNotEmpty &&
            (_consecutiveHigh < maxConsecutiveHigh || _normalQueue.isEmpty);
        final queue = useHigh ? _highQueue : _normalQueue;
        if (useHigh) {
          _consecutiveHigh++;
        } else {
          _consecutiveHigh = 0;
        }

        final transfer = queue.first;
        final frame = transfer.nextFrame();
        try {
          await _sendFrame(frame);
          if (transfer.isDone) {
            queue.removeFirst();
            if (!transfer.completer.isCompleted) {
              transfer.completer.complete();
            }
          }
        } catch (error, stackTrace) {
          if (queue.isNotEmpty && identical(queue.first, transfer)) {
            queue.removeFirst();
          }
          if (!transfer.completer.isCompleted) {
            transfer.completer.completeError(error, stackTrace);
          }
          if (!_isLinkReady()) {
            abortAll(error, stackTrace);
            break;
          }
        }
      }
    } finally {
      _draining = false;
    }
  }

  void abortAll(Object error, [StackTrace? stackTrace]) {
    _aborted = true;
    while (_highQueue.isNotEmpty) {
      final t = _highQueue.removeFirst();
      if (!t.completer.isCompleted) {
        t.completer.completeError(error, stackTrace);
      }
    }
    while (_normalQueue.isNotEmpty) {
      final t = _normalQueue.removeFirst();
      if (!t.completer.isCompleted) {
        t.completer.completeError(error, stackTrace);
      }
    }
  }
}

class BlePacketTransport implements PacketTransport {
  BlePacketTransport({
    required FlutterBluePlusDeviceConnection deviceConnection,
    BlePeripheralPacketChannel? peripheralChannel,
    PacketCodec codec = const PacketCodec(),
    BlePacketChunker? chunker,
    BlePacketReassembler? reassembler,
    this.onPeerDisconnected,
    this.onPeerReady,
  }) : _deviceConnection = deviceConnection,
       _peripheralChannel = peripheralChannel,
       _codec = codec,
       _chunker = chunker ?? BlePacketChunker(),
       _reassembler = reassembler ?? BlePacketReassembler() {
    _initializePeripheral();
  }

  final FlutterBluePlusDeviceConnection _deviceConnection;
  final BlePeripheralPacketChannel? _peripheralChannel;
  final PacketCodec _codec;
  final BlePacketChunker _chunker;
  final BlePacketReassembler _reassembler;

  /// Invoked when an active Central GATT channel disconnects or becomes
  /// unready so recovery can clean up routes and schedule reconnection.
  void Function(String peerId)? onPeerDisconnected;

  /// Invoked when a peer channel or peripheral subscription becomes ready for
  /// messaging so pending messages can be flushed.
  void Function(String peerId)? onPeerReady;

  final StreamController<OfflinkPacket> _incomingPackets =
      StreamController<OfflinkPacket>.broadcast();
  final StreamController<({OfflinkPacket packet, String fromPeerId})>
  _incomingPacketsWithSource =
      StreamController<({OfflinkPacket packet, String fromPeerId})>.broadcast();
  final StreamController<({String peerId, bool connected})>
  _peerConnectionEvents =
      StreamController<({String peerId, bool connected})>.broadcast();

  final Map<String, BlePacketChannel> _channels = <String, BlePacketChannel>{};
  final Map<String, _LinkSendScheduler> _centralSchedulers =
      <String, _LinkSendScheduler>{};
  final Map<String, StreamSubscription<Uint8List>> _channelPacketSubscriptions =
      <String, StreamSubscription<Uint8List>>{};
  final Map<String, StreamSubscription<void>> _channelDisconnectSubscriptions =
      <String, StreamSubscription<void>>{};
  final Map<String, int> _peerEpochs = <String, int>{};
  final Map<String, Future<void>> _initializingPeers = <String, Future<void>>{};

  final Set<String> _peripheralPeers = <String>{};
  final Set<String> _knownPeripheralPeers = <String>{};
  _LinkSendScheduler? _peripheralScheduler;
  StreamSubscription<Uint8List>? _peripheralSubscription;
  StreamSubscription<bool>? _peripheralSubChangesSubscription;
  bool _disposed = false;

  static const String _peripheralSourceKey = 'peripheral';

  @override
  Stream<OfflinkPacket> get incomingPackets => _incomingPackets.stream;

  /// Broadcast stream of incoming packets paired with the transport-layer
  /// [fromPeerId] (BLE MAC for central links, or sender/peripheral ID).
  Stream<({OfflinkPacket packet, String fromPeerId})>
  get incomingPacketsWithSource => _incomingPacketsWithSource.stream;

  /// Broadcast stream of authoritative peer readiness (`connected: true`) and
  /// disconnect/unsubscription (`connected: false`) events.
  Stream<({String peerId, bool connected})> get peerConnectionEvents =>
      _peerConnectionEvents.stream;

  void _emitPeerConnection(String peerId, bool connected) {
    if (!_disposed && !_peerConnectionEvents.isClosed) {
      _peerConnectionEvents.add((peerId: peerId, connected: connected));
    }
  }

  void registerConnectedPeer(String peerId) {
    _knownPeripheralPeers.add(peerId);
    if (_peripheralChannel == null || _peripheralChannel.isSubscribed) {
      final added = _peripheralPeers.add(peerId);
      if (added) {
        _emitPeerConnection(peerId, true);
      }
    }
  }

  void unregisterConnectedPeer(String peerId) {
    final removed = _peripheralPeers.remove(peerId);
    _knownPeripheralPeers.remove(peerId);
    if (removed) {
      _emitPeerConnection(peerId, false);
    }
  }

  void _initializePeripheral() {
    final peripheral = _peripheralChannel;
    if (peripheral == null) {
      return;
    }

    _peripheralSubscription = peripheral.incomingData.listen((bytes) {
      if (_disposed) return;
      try {
        final assembled = _reassembler.ingest(_peripheralSourceKey, bytes);
        if (assembled == null) {
          return;
        }
        final encoded = utf8.decode(assembled);
        final packet = _codec.decode(encoded);

        if (packet.senderNodeId.isNotEmpty) {
          _knownPeripheralPeers.add(packet.senderNodeId);
          _peripheralPeers.add(packet.senderNodeId);
        }

        if (!_incomingPackets.isClosed) {
          _incomingPackets.add(packet);
        }
        if (!_incomingPacketsWithSource.isClosed) {
          _incomingPacketsWithSource.add((
            packet: packet,
            fromPeerId: packet.senderNodeId.isNotEmpty
                ? packet.senderNodeId
                : _peripheralSourceKey,
          ));
        }
      } catch (_) {
        // Ignore malformed peripheral BLE packets safely.
      }
    });

    _peripheralSubChangesSubscription = peripheral.subscriptionChanges.listen((
      subscribed,
    ) {
      if (_disposed) return;
      if (!subscribed) {
        _peripheralScheduler?.abortAll(
          const BlePeripheralNotSubscribedException(),
        );
        _peripheralScheduler = null;
        _reassembler.clearSource(_peripheralSourceKey);
        final lostPeers = _peripheralPeers.toList();
        _peripheralPeers.clear();
        for (final peerId in lostPeers) {
          _emitPeerConnection(peerId, false);
        }
      } else {
        for (final peerId in _knownPeripheralPeers.toList()) {
          final added = _peripheralPeers.add(peerId);
          if (added) {
            _emitPeerConnection(peerId, true);
          }
          onPeerReady?.call(peerId);
        }
      }
    });
  }

  Future<void> initializePeer(String peerId) {
    if (_disposed) {
      return Future<void>.error(
        StateError('Cannot initialize peer on a disposed BlePacketTransport.'),
      );
    }

    final inFlight = _initializingPeers[peerId];
    if (inFlight != null) {
      return inFlight;
    }

    final future = _initializePeerInternal(peerId).whenComplete(() {
      _initializingPeers.remove(peerId);
    });
    _initializingPeers[peerId] = future;
    return future;
  }

  Future<void> _initializePeerInternal(String peerId) async {
    final epoch = (_peerEpochs[peerId] ?? 0) + 1;
    _peerEpochs[peerId] = epoch;

    await _cleanupCentralChannel(peerId);

    final channel = await _deviceConnection.createPacketChannel(peerId);

    try {
      await channel.initialize();
    } catch (_) {
      await channel.dispose();
      rethrow;
    }

    if (_disposed || epoch != _peerEpochs[peerId] || !channel.isReady) {
      await channel.dispose();
      if (_disposed || epoch != _peerEpochs[peerId]) {
        return;
      }
      throw StateError(
        'BLE packet channel failed readiness check for $peerId.',
      );
    }

    _channels[peerId] = channel;
    _centralSchedulers[peerId] = _LinkSendScheduler(
      sendFrame: channel.sendBytes,
      isLinkReady: () => channel.isReady,
    );

    _channelPacketSubscriptions[peerId] = channel.incomingPackets.listen((
      bytes,
    ) {
      if (_disposed || epoch != _peerEpochs[peerId]) {
        return;
      }
      try {
        final assembled = _reassembler.ingest('central:$peerId', bytes);
        if (assembled == null) {
          return;
        }
        final encoded = utf8.decode(assembled);
        final packet = _codec.decode(encoded);

        if (!_incomingPackets.isClosed) {
          _incomingPackets.add(packet);
        }
        if (!_incomingPacketsWithSource.isClosed) {
          _incomingPacketsWithSource.add((packet: packet, fromPeerId: peerId));
        }
      } catch (_) {
        // Ignore malformed BLE packets safely.
      }
    });

    _channelDisconnectSubscriptions[peerId] = channel.disconnected.listen((_) {
      _handleCentralChannelDisconnected(peerId, epoch);
    });

    _emitPeerConnection(peerId, true);
    onPeerReady?.call(peerId);
  }

  void _handleCentralChannelDisconnected(String peerId, int epoch) {
    if (_disposed || epoch != _peerEpochs[peerId]) {
      return;
    }
    _peerEpochs[peerId] = epoch + 1;
    unawaited(_cleanupCentralChannel(peerId));
    _emitPeerConnection(peerId, false);
    onPeerDisconnected?.call(peerId);
  }

  Future<void> _cleanupCentralChannel(String peerId) async {
    _centralSchedulers
        .remove(peerId)
        ?.abortAll(StateError('BLE central channel disconnected for $peerId.'));
    _reassembler.clearSource('central:$peerId');
    await _channelPacketSubscriptions.remove(peerId)?.cancel();
    await _channelDisconnectSubscriptions.remove(peerId)?.cancel();
    final existing = _channels.remove(peerId);
    await existing?.dispose();
  }

  static bool _isHighPriority(OfflinkMessageType type) {
    switch (type) {
      case OfflinkMessageType.acknowledgement:
      case OfflinkMessageType.handshakeInit:
      case OfflinkMessageType.handshakeResponse:
      case OfflinkMessageType.connectionRequest:
      case OfflinkMessageType.connectionResponse:
        return true;
      case OfflinkMessageType.text:
      case OfflinkMessageType.encrypted:
      case OfflinkMessageType.groupMessage:
      case OfflinkMessageType.groupMembership:
      case OfflinkMessageType.location:
        return false;
    }
  }

  @override
  Future<void> sendPacket({
    required String peerId,
    required OfflinkPacket packet,
  }) async {
    if (_disposed) {
      throw StateError('BlePacketTransport has been disposed.');
    }

    final highPriority = _isHighPriority(packet.messageType);
    final channel = _channels[peerId];

    if (channel != null) {
      if (!channel.isReady) {
        final epoch = _peerEpochs[peerId] ?? 0;
        _handleCentralChannelDisconnected(peerId, epoch);
        throw StateError('BLE packet channel is not ready for peer: $peerId');
      }
      final packetBytes = Uint8List.fromList(
        utf8.encode(_codec.encode(packet)),
      );
      final frames = _chunker.chunk(
        packetBytes,
        maxPayloadBytes: channel.maxPayloadBytes,
      );
      final scheduler = _centralSchedulers[peerId] ??= _LinkSendScheduler(
        sendFrame: channel.sendBytes,
        isLinkReady: () => channel.isReady,
      );
      try {
        await scheduler.enqueue(frames, highPriority: highPriority);
      } catch (_) {
        if (!channel.isReady) {
          final epoch = _peerEpochs[peerId] ?? 0;
          _handleCentralChannelDisconnected(peerId, epoch);
        }
        rethrow;
      }
      return;
    }

    final peripheral = _peripheralChannel;
    if (peripheral != null) {
      if (!peripheral.isSubscribed) {
        throw const BlePeripheralNotSubscribedException();
      }
      final packetBytes = Uint8List.fromList(
        utf8.encode(_codec.encode(packet)),
      );
      final frames = _chunker.chunk(
        packetBytes,
        maxPayloadBytes: peripheral.maxPayloadBytes,
      );
      final scheduler = _peripheralScheduler ??= _LinkSendScheduler(
        sendFrame: peripheral.sendData,
        isLinkReady: () => peripheral.isSubscribed,
      );
      await scheduler.enqueue(frames, highPriority: highPriority);
      return;
    }

    throw StateError('BLE packet channel is not initialized for peer: $peerId');
  }

  Future<void> removePeer(String peerId) async {
    _peerEpochs[peerId] = (_peerEpochs[peerId] ?? 0) + 1;
    final hadPeer =
        _channels.containsKey(peerId) || _peripheralPeers.contains(peerId);
    _peripheralPeers.remove(peerId);
    _knownPeripheralPeers.remove(peerId);
    await _cleanupCentralChannel(peerId);
    if (hadPeer) {
      _emitPeerConnection(peerId, false);
    }
  }

  bool hasChannel(String peerId) {
    final channel = _channels[peerId];
    if (channel != null && channel.isReady) {
      return true;
    }
    return _peripheralPeers.contains(peerId) &&
        (_peripheralChannel?.isSubscribed ?? false);
  }

  @override
  List<String> get connectedPeerIds {
    final readyCentral = _channels.entries
        .where((e) => e.value.isReady)
        .map((e) => e.key);
    final peripheralSubscribed = _peripheralChannel?.isSubscribed ?? false;
    return <String>{
      ...readyCentral,
      if (peripheralSubscribed) ..._peripheralPeers,
    }.toList();
  }

  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;

    for (final peerId in _channels.keys.toList()) {
      _peerEpochs[peerId] = (_peerEpochs[peerId] ?? 0) + 1;
      await _cleanupCentralChannel(peerId);
    }

    _peripheralScheduler?.abortAll(StateError('BlePacketTransport disposed.'));
    _peripheralScheduler = null;
    _reassembler.dispose();

    _channels.clear();
    _centralSchedulers.clear();
    _peripheralPeers.clear();
    _knownPeripheralPeers.clear();

    await _peripheralSubscription?.cancel();
    _peripheralSubscription = null;
    await _peripheralSubChangesSubscription?.cancel();
    _peripheralSubChangesSubscription = null;
    await _peripheralChannel?.dispose();

    if (!_incomingPackets.isClosed) {
      await _incomingPackets.close();
    }
    if (!_incomingPacketsWithSource.isClosed) {
      await _incomingPacketsWithSource.close();
    }
    if (!_peerConnectionEvents.isClosed) {
      await _peerConnectionEvents.close();
    }
  }
}
