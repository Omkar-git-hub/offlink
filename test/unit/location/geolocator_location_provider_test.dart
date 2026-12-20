import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:offlink/data/location/geolocator_location_provider.dart';
import 'package:offlink/domain/location/location_provider.dart';

Position _pos({
  required double lat,
  required double lon,
  required DateTime timestamp,
  double accuracy = 12.0,
}) {
  return Position(
    latitude: lat,
    longitude: lon,
    timestamp: timestamp,
    accuracy: accuracy,
    altitude: 0,
    altitudeAccuracy: 0,
    heading: 0,
    headingAccuracy: 0,
    speed: 0,
    speedAccuracy: 0,
  );
}

void main() {
  group('GeolocatorLocationProvider', () {
    test('returns primary position when acquisition succeeds', () async {
      final now = DateTime.now().toUtc();
      final provider = GeolocatorLocationProvider(
        isLocationServiceEnabledFn: () async => true,
        checkPermissionFn: () async => LocationPermission.whileInUse,
        getCurrentPositionFn:
            ({
              required accuracy,
              required timeLimit,
              required forceLocationManager,
            }) async => _pos(lat: 18.5204, lon: 73.8567, timestamp: now),
      );

      final result = await provider.getCurrentPosition();
      expect(result.latitude, 18.5204);
      expect(result.longitude, 73.8567);
    });

    test(
      'falls back to recent lastKnownPosition when primary GPS times out',
      () async {
        final recent = DateTime.now().toUtc().subtract(
          const Duration(minutes: 2),
        );
        final provider = GeolocatorLocationProvider(
          primaryTimeout: const Duration(milliseconds: 20),
          isLocationServiceEnabledFn: () async => true,
          checkPermissionFn: () async => LocationPermission.whileInUse,
          getCurrentPositionFn:
              ({
                required accuracy,
                required timeLimit,
                required forceLocationManager,
              }) async {
                throw TimeoutException('Primary fix timed out');
              },
          getLastKnownPositionFn: () async =>
              _pos(lat: 19.0760, lon: 72.8777, timestamp: recent),
        );

        final result = await provider.getCurrentPosition();
        expect(result.latitude, 19.0760);
        expect(result.longitude, 72.8777);
      },
    );

    test(
      'falls back to low-accuracy LocationManager fix when primary times out and cached is stale',
      () async {
        final stale = DateTime.now().toUtc().subtract(const Duration(hours: 2));
        final now = DateTime.now().toUtc();
        var calls = 0;

        final provider = GeolocatorLocationProvider(
          primaryTimeout: const Duration(milliseconds: 20),
          fallbackTimeout: const Duration(milliseconds: 50),
          isLocationServiceEnabledFn: () async => true,
          checkPermissionFn: () async => LocationPermission.whileInUse,
          getCurrentPositionFn:
              ({
                required accuracy,
                required timeLimit,
                required forceLocationManager,
              }) async {
                calls++;
                if (!forceLocationManager) {
                  throw TimeoutException('Fused provider timed out');
                }
                expect(accuracy, LocationAccuracy.low);
                return _pos(lat: 12.9716, lon: 77.5946, timestamp: now);
              },
          getLastKnownPositionFn: () async =>
              _pos(lat: 1.0, lon: 1.0, timestamp: stale),
        );

        final result = await provider.getCurrentPosition();
        expect(calls, 2);
        expect(result.latitude, 12.9716);
        expect(result.longitude, 77.5946);
      },
    );

    test(
      'throws LocationException(timeout) when primary, cache, and fallback all fail',
      () async {
        final provider = GeolocatorLocationProvider(
          primaryTimeout: const Duration(milliseconds: 15),
          fallbackTimeout: const Duration(milliseconds: 15),
          isLocationServiceEnabledFn: () async => true,
          checkPermissionFn: () async => LocationPermission.whileInUse,
          getCurrentPositionFn:
              ({
                required accuracy,
                required timeLimit,
                required forceLocationManager,
              }) async {
                throw TimeoutException('No GPS lock');
              },
          getLastKnownPositionFn: () async => null,
        );

        expect(
          () => provider.getCurrentPosition(),
          throwsA(
            isA<LocationException>().having(
              (e) => e.reason,
              'reason',
              LocationFailureReason.timeout,
            ),
          ),
        );
      },
    );

    test(
      'throws LocationException(serviceDisabled) when GPS is disabled',
      () async {
        final provider = GeolocatorLocationProvider(
          isLocationServiceEnabledFn: () async => false,
        );

        expect(
          () => provider.getCurrentPosition(),
          throwsA(
            isA<LocationException>().having(
              (e) => e.reason,
              'reason',
              LocationFailureReason.serviceDisabled,
            ),
          ),
        );
      },
    );

    test(
      'throws LocationException(permissionDeniedForever) when permanently denied',
      () async {
        final provider = GeolocatorLocationProvider(
          isLocationServiceEnabledFn: () async => true,
          checkPermissionFn: () async => LocationPermission.deniedForever,
        );

        expect(
          () => provider.getCurrentPosition(),
          throwsA(
            isA<LocationException>().having(
              (e) => e.reason,
              'reason',
              LocationFailureReason.permissionDeniedForever,
            ),
          ),
        );
      },
    );
  });
}
