import 'position_data.dart';

/// Permission status for location services.
enum LocationPermissionStatus {
  /// Permission has been granted for foreground location access.
  granted,

  /// Permission was denied by the user.
  denied,

  /// Permission was permanently denied by the user and must be opened in settings.
  deniedForever,

  /// Location hardware/services (GPS) are disabled on the device.
  serviceDisabled,
}

/// Categorized failure reasons during device location acquisition.
enum LocationFailureReason {
  serviceDisabled,
  permissionDenied,
  permissionDeniedForever,
  timeout,
  unavailable,
}

/// Structured exception thrown when device location cannot be acquired.
class LocationException implements Exception {
  const LocationException(this.reason, this.message);

  final LocationFailureReason reason;
  final String message;

  @override
  String toString() => message;
}

/// Abstract contract for device location queries.
///
/// Implementations adapt platform location APIs (e.g., Geolocator) or
/// provide deterministic test mocks without requiring physical GPS hardware.
abstract class LocationProvider {
  /// Returns whether device location services (GPS/network) are enabled.
  Future<bool> isLocationServiceEnabled();

  /// Checks the current location permission status without prompting.
  Future<LocationPermissionStatus> checkPermission();

  /// Requests location permission from the user.
  Future<LocationPermissionStatus> requestPermission();

  /// Obtains the current device position.
  Future<PositionData> getCurrentPosition({bool highAccuracy = false});
}
