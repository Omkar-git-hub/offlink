import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'ble_packet_framer.dart';
import 'offlink_ble_service.dart';

abstract interface class BlePacketChannel {
  factory BlePacketChannel(BluetoothDevice device) =
      FlutterBluePlusPacketChannel;

  Stream<Uint8List> get incomingPackets;

  /// Emits when the underlying GATT connection drops and this channel is no
  /// longer usable.
  Stream<void> get disconnected;

  /// Whether the channel has completed service discovery, characteristic
  /// resolution, and notification subscription on an active connection.
  bool get isReady;

  /// Maximum ATT payload bytes per write (`clamp(mtu, 23, 512) - 3`).
  int get maxPayloadBytes;

  Future<void> initialize();

  Future<void> sendBytes(Uint8List data);

  Future<void> sendText(String value);

  Future<void> dispose();
}

class FlutterBluePlusPacketChannel implements BlePacketChannel {
  FlutterBluePlusPacketChannel(this._device);

  final BluetoothDevice _device;

  BluetoothCharacteristic? _txCharacteristic;
  BluetoothCharacteristic? _rxCharacteristic;

  StreamSubscription<List<int>>? _notificationSubscription;
  StreamSubscription<BluetoothConnectionState>? _connectionStateSubscription;
  StreamSubscription<int>? _mtuSubscription;

  final StreamController<Uint8List> _incomingPackets =
      StreamController<Uint8List>.broadcast();
  final StreamController<void> _disconnectedController =
      StreamController<void>.broadcast();

  @override
  Stream<Uint8List> get incomingPackets => _incomingPackets.stream;

  @override
  Stream<void> get disconnected => _disconnectedController.stream;

  bool _initialized = false;
  bool _disposed = false;
  bool _hasNotifiedDisconnect = false;
  int _sessionEpoch = 0;
  int _maxPayloadBytes = BleFramingConstants.minPayloadBytes;
  Future<void>? _initializingFuture;

  @override
  int get maxPayloadBytes => _maxPayloadBytes;

  @override
  bool get isReady =>
      _initialized &&
      !_disposed &&
      _txCharacteristic != null &&
      _rxCharacteristic != null &&
      _device.isConnected;

  @override
  Future<void> initialize() {
    if (_disposed) {
      return Future<void>.error(
        StateError('Cannot initialize a disposed BLE packet channel.'),
      );
    }
    if (isReady) {
      return Future<void>.value();
    }
    final inFlight = _initializingFuture;
    if (inFlight != null) {
      return inFlight;
    }

    final future = _initializeInternal().whenComplete(() {
      _initializingFuture = null;
    });
    _initializingFuture = future;
    return future;
  }

  Future<void> _initializeInternal() async {
    final epoch = ++_sessionEpoch;
    _initialized = false;
    _hasNotifiedDisconnect = false;

    await _notificationSubscription?.cancel();
    _notificationSubscription = null;
    await _connectionStateSubscription?.cancel();
    _connectionStateSubscription = null;
    await _mtuSubscription?.cancel();
    _mtuSubscription = null;
    _maxPayloadBytes = BleFramingConstants.minPayloadBytes;
    _txCharacteristic = null;
    _rxCharacteristic = null;

    if (!_device.isConnected) {
      throw StateError('BLE device ${_device.remoteId.str} is not connected.');
    }

    _connectionStateSubscription = _device.connectionState.listen((state) {
      if (_disposed || epoch != _sessionEpoch) {
        return;
      }
      if (state == BluetoothConnectionState.disconnected &&
          (_initialized || !_device.isConnected)) {
        _handleTransportDisconnected(epoch);
      }
    });

    _mtuSubscription = _device.mtu.listen((mtu) {
      if (_disposed || epoch != _sessionEpoch) {
        return;
      }
      _maxPayloadBytes = BleFramingConstants.maxPayloadForMtu(mtu);
    });

    try {
      final negotiated = await _device.requestMtu(512);
      if (!_disposed && epoch == _sessionEpoch) {
        _maxPayloadBytes = BleFramingConstants.maxPayloadForMtu(negotiated);
      }
    } catch (_) {
      // Fall back to current cached MTU or minimum 23 (20-byte payload).
      if (!_disposed && epoch == _sessionEpoch) {
        _maxPayloadBytes = BleFramingConstants.maxPayloadForMtu(_device.mtuNow);
      }
    }

    if (_disposed || epoch != _sessionEpoch || !_device.isConnected) {
      throw StateError(
        'BLE connection was lost during MTU negotiation for ${_device.remoteId.str}.',
      );
    }

    BluetoothService? offlinkService;
    const maxAttempts = 3;

    for (int attempt = 1; attempt <= maxAttempts; attempt++) {
      if (_disposed || epoch != _sessionEpoch || !_device.isConnected) {
        throw StateError(
          'BLE connection was lost during service discovery for ${_device.remoteId.str}.',
        );
      }

      List<BluetoothService> services = [];
      try {
        services = await _device.discoverServices();
      } catch (_) {
        // Transient discovery error on some Android versions.
      }

      for (final service in services) {
        if (_matchesUuid(service.uuid, OfflinkBleService.serviceUuid)) {
          offlinkService = service;
          break;
        }
      }

      if (offlinkService != null) {
        break;
      }

      if (attempt < maxAttempts) {
        // Attempt to clear Android GATT cache if possible to force re-discovery
        try {
          await _device.clearGattCache();
        } catch (_) {
          // Non-Android platforms or unsupported devices ignore this.
        }
        await Future<void>.delayed(Duration(milliseconds: 300 * attempt));
      }
    }

    if (_disposed || epoch != _sessionEpoch || !_device.isConnected) {
      throw StateError(
        'BLE connection was lost before characteristics could be resolved for ${_device.remoteId.str}.',
      );
    }

    if (offlinkService == null) {
      throw OfflinkBleServiceNotFoundException(_device.remoteId.str);
    }

    BluetoothCharacteristic? txChar;
    BluetoothCharacteristic? rxChar;

    for (final characteristic in offlinkService.characteristics) {
      if (_matchesUuid(
        characteristic.uuid,
        OfflinkBleService.txCharacteristicUuid,
      )) {
        txChar = characteristic;
      }

      if (_matchesUuid(
        characteristic.uuid,
        OfflinkBleService.rxCharacteristicUuid,
      )) {
        rxChar = characteristic;
      }
    }

    if (txChar == null) {
      throw StateError('Offlink TX characteristic was not found.');
    }

    if (rxChar == null) {
      throw StateError('Offlink RX characteristic was not found.');
    }

    await txChar.setNotifyValue(true);

    if (_disposed || epoch != _sessionEpoch || !_device.isConnected) {
      throw StateError(
        'BLE connection was lost while enabling notifications for ${_device.remoteId.str}.',
      );
    }

    _txCharacteristic = txChar;
    _rxCharacteristic = rxChar;

    await _notificationSubscription?.cancel();
    _notificationSubscription = txChar.onValueReceived.listen((value) {
      if (_disposed || epoch != _sessionEpoch || value.isEmpty) {
        return;
      }

      _incomingPackets.add(Uint8List.fromList(value));
    });

    _initialized = true;
  }

  void _handleTransportDisconnected(int epoch) {
    if (_disposed || epoch != _sessionEpoch || _hasNotifiedDisconnect) {
      return;
    }
    _hasNotifiedDisconnect = true;
    _initialized = false;
    _txCharacteristic = null;
    _rxCharacteristic = null;
    unawaited(_notificationSubscription?.cancel());
    _notificationSubscription = null;
    if (!_disconnectedController.isClosed) {
      _disconnectedController.add(null);
    }
  }

  @override
  Future<void> sendBytes(Uint8List data) async {
    if (!isReady) {
      throw StateError('BLE packet channel has not been initialized.');
    }

    if (data.isEmpty) {
      throw ArgumentError.value(data, 'data', 'Packet data must not be empty.');
    }

    await _rxCharacteristic!.write(data, withoutResponse: false);
  }

  @override
  Future<void> sendText(String value) async {
    await sendBytes(Uint8List.fromList(utf8.encode(value)));
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _sessionEpoch++;
    _initialized = false;

    await _connectionStateSubscription?.cancel();
    _connectionStateSubscription = null;
    await _mtuSubscription?.cancel();
    _mtuSubscription = null;
    await _notificationSubscription?.cancel();
    _notificationSubscription = null;

    if (!_incomingPackets.isClosed) {
      await _incomingPackets.close();
    }
    if (!_disconnectedController.isClosed) {
      await _disconnectedController.close();
    }

    _txCharacteristic = null;
    _rxCharacteristic = null;
  }

  static bool _matchesUuid(Guid guid, String targetUuid) {
    final target = Guid(targetUuid);
    return guid == target ||
        guid.str128.toLowerCase() == target.str128.toLowerCase();
  }
}

/// Thrown when the required Offlink GATT service cannot be located on a connected peer device.
class OfflinkBleServiceNotFoundException implements Exception {
  const OfflinkBleServiceNotFoundException(this.deviceId);

  final String deviceId;

  @override
  String toString() =>
      'Offlink BLE service was not found on device $deviceId. Ensure Offlink is open and advertising on the other device.';
}
