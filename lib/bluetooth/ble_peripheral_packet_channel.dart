import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_ble_peripheral/flutter_ble_peripheral.dart';

import 'ble_packet_framer.dart';
import 'offlink_ble_service.dart';

/// Thrown when peripheral notification delivery is attempted while no central
/// is subscribed to the TX characteristic.
class BlePeripheralNotSubscribedException implements Exception {
  const BlePeripheralNotSubscribedException([
    this.message = 'No central is subscribed to the TX characteristic.',
  ]);

  final String message;

  @override
  String toString() => 'BlePeripheralNotSubscribedException: $message';
}

abstract interface class BlePeripheralPacketChannel {
  Stream<Uint8List> get incomingData;

  /// Whether at least one central is currently subscribed to the TX
  /// characteristic.
  bool get isSubscribed;

  /// Emits whenever the TX characteristic transitions between subscribed (`true`)
  /// and unsubscribed (`false`).
  Stream<bool> get subscriptionChanges;

  /// Maximum ATT notification payload bytes (`clamp(mtu, 23, 512) - 3`).
  ///
  /// Note: `flutter_ble_peripheral` reports `onMtuChanged` and `onDataReceived`
  /// without a central device address, so peripheral framing assumes a single
  /// active central connection.
  int get maxPayloadBytes;

  Future<void> sendData(Uint8List data);

  Future<void> dispose();
}

class FlutterBlePeripheralPacketChannel implements BlePeripheralPacketChannel {
  FlutterBlePeripheralPacketChannel({FlutterBlePeripheral? peripheral})
    : _peripheral = peripheral ?? FlutterBlePeripheral() {
    _initListeners();
  }

  final FlutterBlePeripheral _peripheral;

  final StreamController<bool> _subscriptionChangesController =
      StreamController<bool>.broadcast();

  StreamSubscription<GattSubscription>? _characteristicSubSubscription;
  StreamSubscription<PeripheralState>? _peripheralStateSubscription;
  StreamSubscription<int>? _mtuSubscription;

  bool _isSubscribed = false;
  bool _disposed = false;
  int _stateSeq = 0;
  int _maxPayloadBytes = BleFramingConstants.minPayloadBytes;

  @override
  Stream<Uint8List> get incomingData => _peripheral.onDataReceived;

  @override
  bool get isSubscribed => _isSubscribed && !_disposed;

  @override
  Stream<bool> get subscriptionChanges => _subscriptionChangesController.stream;

  @override
  int get maxPayloadBytes => _maxPayloadBytes;

  void _initListeners() {
    _mtuSubscription = _peripheral.onMtuChanged.listen((mtu) {
      if (_disposed) return;
      _maxPayloadBytes = BleFramingConstants.maxPayloadForMtu(mtu);
    });

    _characteristicSubSubscription = _peripheral
        .onCharacteristicSubscriptionChanged
        .listen((sub) {
          if (_disposed) return;
          if (_matchesUuid(
            sub.characteristicUuid,
            OfflinkBleService.txCharacteristicUuid,
          )) {
            _stateSeq++;
            _updateSubscribed(sub.subscribed);
          }
        });

    final stateStream = _peripheral.onPeripheralStateChanged;
    if (stateStream != null) {
      _peripheralStateSubscription = stateStream.listen((state) {
        if (_disposed) return;
        switch (state) {
          case PeripheralState.idle:
          case PeripheralState.poweredOff:
          case PeripheralState.unsupported:
          case PeripheralState.unauthorized:
          case PeripheralState.unknown:
          case PeripheralState.locationServicesDisabled:
          case PeripheralState.shouldShowRequestPermissionRationale:
            _stateSeq++;
            _updateSubscribed(false);
            break;
          case PeripheralState.advertising:
            // When the last central disconnects cleanly, GattServerCallback
            // transitions state back to advertising. Verify actual TX
            // subscription asynchronously without letting stale reads win.
            final seq = ++_stateSeq;
            unawaited(_verifySubscription(seq));
            break;
          case PeripheralState.connected:
            break;
        }
      });
    }
  }

  Future<void> _verifySubscription(int seq) async {
    try {
      final stillSubscribed = await _peripheral.isSubscribedTo(
        OfflinkBleService.txCharacteristicUuid,
      );
      if (_disposed || seq != _stateSeq) {
        return;
      }
      _updateSubscribed(stillSubscribed);
    } catch (_) {
      // Ignore query errors on unsupported platforms/test environments.
    }
  }

  void _updateSubscribed(bool subscribed) {
    if (_disposed || _isSubscribed == subscribed) {
      return;
    }
    _isSubscribed = subscribed;
    if (!subscribed) {
      _maxPayloadBytes = BleFramingConstants.minPayloadBytes;
    }
    if (!_subscriptionChangesController.isClosed) {
      _subscriptionChangesController.add(subscribed);
    }
  }

  @override
  Future<void> sendData(Uint8List data) async {
    if (_disposed) {
      throw StateError('BLE peripheral packet channel has been disposed.');
    }
    if (data.isEmpty) {
      throw ArgumentError.value(data, 'data', 'BLE data must not be empty.');
    }
    if (!isSubscribed) {
      throw const BlePeripheralNotSubscribedException();
    }

    try {
      await _peripheral.sendData(
        data,
        characteristicUuid: OfflinkBleService.txCharacteristicUuid,
      );
    } on PlatformException catch (error) {
      if (error.code.toUpperCase() == 'SEND_FAILED') {
        _stateSeq++;
        _updateSubscribed(false);
        throw BlePeripheralNotSubscribedException(
          error.message ?? 'No central is subscribed to that characteristic.',
        );
      }
      rethrow;
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) {
      return;
    }
    _disposed = true;
    _isSubscribed = false;
    await _characteristicSubSubscription?.cancel();
    _characteristicSubSubscription = null;
    await _peripheralStateSubscription?.cancel();
    _peripheralStateSubscription = null;
    await _mtuSubscription?.cancel();
    _mtuSubscription = null;
    if (!_subscriptionChangesController.isClosed) {
      await _subscriptionChangesController.close();
    }
  }

  static bool _matchesUuid(String actual, String expected) {
    final a = actual.replaceAll('-', '').toLowerCase();
    final e = expected.replaceAll('-', '').toLowerCase();
    return a == e ||
        (a.length == 4 &&
            e.endsWith('${a}00001000800000805f9b34fb'.replaceAll('-', '')));
  }
}
