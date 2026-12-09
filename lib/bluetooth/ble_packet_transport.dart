// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../domain/protocol/offlink_packet.dart';
import '../domain/protocol/packet_codec.dart';
import '../domain/protocol/packet_transport.dart';
import 'ble_packet_channel.dart';
import 'ble_peripheral_packet_channel.dart';
import 'flutter_blue_plus_device_connection.dart';

class BlePacketTransport implements PacketTransport {
  BlePacketTransport({
    required FlutterBluePlusDeviceConnection deviceConnection,
    BlePeripheralPacketChannel? peripheralChannel,
    PacketCodec codec = const PacketCodec(),
    this.onPeerDisconnected,
    this.onPeerReady,
  }) : _deviceConnection = deviceConnection,
       _peripheralChannel = peripheralChannel,
       _codec = codec {
    _initializePeripheral();
  }

  final FlutterBluePlusDeviceConnection _deviceConnection;
  final BlePeripheralPacketChannel? _peripheralChannel;
  final PacketCodec _codec;

  /// Invoked when an active Central GATT channel disconnects or becomes
  /// unready so recovery can clean up routes and schedule reconnection.
  void Function(String peerId)? onPeerDisconnected;

  /// Invoked when a peer channel or peripheral subscription becomes ready for
  /// messaging so pending messages can be flushed.
  void Function(String peerId)? onPeerReady;

  final StreamController<OfflinkPacket> _incomingPackets =
      StreamController<OfflinkPacket>.broadcast();

  final Map<String, BlePacketChannel> _channels = <String, BlePacketChannel>{};
  final Map<String, StreamSubscription<Uint8List>> _channelPacketSubscriptions =
      <String, StreamSubscription<Uint8List>>{};
  final Map<String, StreamSubscription<void>> _channelDisconnectSubscriptions =
      <String, StreamSubscription<void>>{};
  final Map<String, int> _peerEpochs = <String, int>{};
  final Map<String, Future<void>> _initializingPeers = <String, Future<void>>{};

  final Set<String> _peripheralPeers = <String>{};
  final Set<String> _knownPeripheralPeers = <String>{};
  StreamSubscription<Uint8List>? _peripheralSubscription;
  StreamSubscription<bool>? _peripheralSubChangesSubscription;
  bool _disposed = false;

  @override
  Stream<OfflinkPacket> get incomingPackets => _incomingPackets.stream;

  void registerConnectedPeer(String peerId) {
    _knownPeripheralPeers.add(peerId);
    if (_peripheralChannel == null || _peripheralChannel.isSubscribed) {
      _peripheralPeers.add(peerId);
    }
  }

  void unregisterConnectedPeer(String peerId) {
    _peripheralPeers.remove(peerId);
    _knownPeripheralPeers.remove(peerId);
  }

  void _initializePeripheral() {
    final peripheral = _peripheralChannel;
    if (peripheral == null) {
      return;
    }

    _peripheralSubscription = peripheral.incomingData.listen((bytes) {
      if (_disposed) return;
      try {
        final encoded = utf8.decode(bytes);
        final packet = _codec.decode(encoded);

        if (packet.senderNodeId.isNotEmpty) {
          _knownPeripheralPeers.add(packet.senderNodeId);
          _peripheralPeers.add(packet.senderNodeId);
        }

        if (!_incomingPackets.isClosed) {
          _incomingPackets.add(packet);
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
        _peripheralPeers.clear();
      } else {
        _peripheralPeers.addAll(_knownPeripheralPeers);
        for (final peerId in _knownPeripheralPeers.toList()) {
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

    _channelPacketSubscriptions[peerId] = channel.incomingPackets.listen((
      bytes,
    ) {
      if (_disposed || epoch != _peerEpochs[peerId]) {
        return;
      }
      try {
        final encoded = utf8.decode(bytes);
        final packet = _codec.decode(encoded);

        if (!_incomingPackets.isClosed) {
          _incomingPackets.add(packet);
        }
      } catch (_) {
        // Ignore malformed BLE packets safely.
      }
    });

    _channelDisconnectSubscriptions[peerId] = channel.disconnected.listen((_) {
      _handleCentralChannelDisconnected(peerId, epoch);
    });

    onPeerReady?.call(peerId);
  }

  void _handleCentralChannelDisconnected(String peerId, int epoch) {
    if (_disposed || epoch != _peerEpochs[peerId]) {
      return;
    }
    _peerEpochs[peerId] = epoch + 1;
    unawaited(_cleanupCentralChannel(peerId));
    onPeerDisconnected?.call(peerId);
  }

  Future<void> _cleanupCentralChannel(String peerId) async {
    await _channelPacketSubscriptions.remove(peerId)?.cancel();
    await _channelDisconnectSubscriptions.remove(peerId)?.cancel();
    final existing = _channels.remove(peerId);
    await existing?.dispose();
  }

  @override
  Future<void> sendPacket({
    required String peerId,
    required OfflinkPacket packet,
  }) async {
    if (_disposed) {
      throw StateError('BlePacketTransport has been disposed.');
    }

    final channel = _channels[peerId];

    if (channel != null) {
      if (!channel.isReady) {
        final epoch = _peerEpochs[peerId] ?? 0;
        _handleCentralChannelDisconnected(peerId, epoch);
        throw StateError('BLE packet channel is not ready for peer: $peerId');
      }
      final encoded = _codec.encode(packet);
      try {
        await channel.sendBytes(Uint8List.fromList(utf8.encode(encoded)));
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
      final encoded = _codec.encode(packet);
      await peripheral.sendData(Uint8List.fromList(utf8.encode(encoded)));
      return;
    }

    throw StateError('BLE packet channel is not initialized for peer: $peerId');
  }

  Future<void> removePeer(String peerId) async {
    _peerEpochs[peerId] = (_peerEpochs[peerId] ?? 0) + 1;
    _peripheralPeers.remove(peerId);
    _knownPeripheralPeers.remove(peerId);
    await _cleanupCentralChannel(peerId);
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

    _channels.clear();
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
  }
}
