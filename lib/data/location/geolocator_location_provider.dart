import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../../domain/location/location_provider.dart';
import '../../domain/location/position_data.dart';

typedef GeolocatorServiceEnabledFn = Future<bool> Function();
typedef GeolocatorPermissionFn = Future<LocationPermission> Function();
typedef GeolocatorGetCurrentPositionFn =
    Future<Position> Function({
      required LocationAccuracy accuracy,
      required Duration timeLimit,
      required bool forceLocationManager,
    });
typedef GeolocatorGetLastKnownPositionFn = Future<Position?> Function();

/// Concrete implementation of [LocationProvider] using `package:geolocator`.
///
/// Offline/indoor devices often lack A-GPS network assistance and may take
/// longer than a single short fix window. When the primary fix times out,
/// this provider falls back to a recent cached OS position or a low-accuracy
/// LocationManager fix before reporting a timeout.
class GeolocatorLocationProvider implements LocationProvider {
  const GeolocatorLocationProvider({
    this.primaryTimeout = const Duration(seconds: 20),
    this.fallbackTimeout = const Duration(seconds: 10),
    this.maxLastKnownAge = const Duration(minutes: 15),
    this._isLocationServiceEnabledFn,
    this._checkPermissionFn,
    this._requestPermissionFn,
    this._getCurrentPositionFn,
    this._getLastKnownPositionFn,
  });

  final Duration primaryTimeout;
  final Duration fallbackTimeout;
  final Duration maxLastKnownAge;

  final GeolocatorServiceEnabledFn? _isLocationServiceEnabledFn;
  final GeolocatorPermissionFn? _checkPermissionFn;
  final GeolocatorPermissionFn? _requestPermissionFn;
  final GeolocatorGetCurrentPositionFn? _getCurrentPositionFn;
  final GeolocatorGetLastKnownPositionFn? _getLastKnownPositionFn;

  @override
  Future<bool> isLocationServiceEnabled() async {
    try {
      final fn = _isLocationServiceEnabledFn;
      return fn != null
          ? await fn()
          : await Geolocator.isLocationServiceEnabled();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<LocationPermissionStatus> checkPermission() async {
    try {
      final serviceEnabled = await isLocationServiceEnabled();
      if (!serviceEnabled) {
        return LocationPermissionStatus.serviceDisabled;
      }

      final fn = _checkPermissionFn;
      final permission = fn != null
          ? await fn()
          : await Geolocator.checkPermission();
      return _mapPermission(permission);
    } catch (_) {
      return LocationPermissionStatus.denied;
    }
  }

  @override
  Future<LocationPermissionStatus> requestPermission() async {
    try {
      final serviceEnabled = await isLocationServiceEnabled();
      if (!serviceEnabled) {
        return LocationPermissionStatus.serviceDisabled;
      }

      final checkFn = _checkPermissionFn;
      var permission = checkFn != null
          ? await checkFn()
          : await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        final reqFn = _requestPermissionFn;
        permission = reqFn != null
            ? await reqFn()
            : await Geolocator.requestPermission();
      }

      return _mapPermission(permission);
    } catch (_) {
      return LocationPermissionStatus.denied;
    }
  }

  @override
  Future<PositionData> getCurrentPosition({bool highAccuracy = false}) async {
    final serviceEnabled = await isLocationServiceEnabled();
    if (!serviceEnabled) {
      throw const LocationException(
        LocationFailureReason.serviceDisabled,
        'Location services are disabled on this device. Please turn on GPS.',
      );
    }

    final permission = await checkPermission();
    if (permission == LocationPermissionStatus.deniedForever) {
      throw const LocationException(
        LocationFailureReason.permissionDeniedForever,
        'Location permission is permanently denied. Enable it in App Settings.',
      );
    }
    if (permission != LocationPermissionStatus.granted) {
      throw const LocationException(
        LocationFailureReason.permissionDenied,
        'Location permission is not granted.',
      );
    }

    try {
      final position = await _fetchPosition(
        accuracy: highAccuracy
            ? LocationAccuracy.high
            : LocationAccuracy.medium,
        timeLimit: primaryTimeout,
        forceLocationManager: false,
      );
      return _toPositionData(position);
    } on TimeoutException {
      final cached = await _tryRecentLastKnownPosition();
      if (cached != null) {
        return _toPositionData(cached);
      }

      try {
        final fallback = await _fetchPosition(
          accuracy: LocationAccuracy.low,
          timeLimit: fallbackTimeout,
          forceLocationManager: true,
        );
        return _toPositionData(fallback);
      } on TimeoutException {
        throw const LocationException(
          LocationFailureReason.timeout,
          'Timed out waiting for a GPS fix. Move to an area with clearer sky view and try again.',
        );
      } on LocationServiceDisabledException {
        throw const LocationException(
          LocationFailureReason.serviceDisabled,
          'Location services were disabled before a GPS fix could be obtained.',
        );
      }
    } on LocationServiceDisabledException {
      throw const LocationException(
        LocationFailureReason.serviceDisabled,
        'Location services are disabled on this device. Please turn on GPS.',
      );
    } on PermissionDeniedException {
      throw const LocationException(
        LocationFailureReason.permissionDenied,
        'Location permission is not granted.',
      );
    }
  }

  Future<Position> _fetchPosition({
    required LocationAccuracy accuracy,
    required Duration timeLimit,
    required bool forceLocationManager,
  }) {
    final customFn = _getCurrentPositionFn;
    if (customFn != null) {
      return customFn(
        accuracy: accuracy,
        timeLimit: timeLimit,
        forceLocationManager: forceLocationManager,
      ).timeout(timeLimit);
    }

    final LocationSettings settings;
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.android) {
      settings = AndroidSettings(
        accuracy: accuracy,
        timeLimit: timeLimit,
        forceLocationManager: forceLocationManager,
      );
    } else {
      settings = LocationSettings(accuracy: accuracy, timeLimit: timeLimit);
    }

    return Geolocator.getCurrentPosition(
      locationSettings: settings,
    ).timeout(timeLimit);
  }

  Future<Position?> _tryRecentLastKnownPosition() async {
    try {
      final customFn = _getLastKnownPositionFn;
      final position = customFn != null
          ? await customFn()
          : await Geolocator.getLastKnownPosition();
      if (position == null) return null;

      final age = DateTime.now().toUtc().difference(position.timestamp.toUtc());
      if (age > maxLastKnownAge) {
        return null;
      }
      return position;
    } catch (_) {
      return null;
    }
  }

  PositionData _toPositionData(Position position) {
    return PositionData(
      latitude: position.latitude,
      longitude: position.longitude,
      timestamp: position.timestamp.toUtc(),
      accuracy: position.accuracy,
      altitude: position.altitude,
      speed: position.speed,
      heading: position.heading,
    );
  }

  LocationPermissionStatus _mapPermission(LocationPermission permission) {
    switch (permission) {
      case LocationPermission.always:
      case LocationPermission.whileInUse:
        return LocationPermissionStatus.granted;
      case LocationPermission.deniedForever:
        return LocationPermissionStatus.deniedForever;
      case LocationPermission.denied:
      case LocationPermission.unableToDetermine:
        return LocationPermissionStatus.denied;
    }
  }
}
