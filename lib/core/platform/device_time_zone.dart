import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_timezone/flutter_timezone.dart';

/// Reads the IANA id of the device's current time zone, or null if the
/// platform cannot tell.
typedef DeviceTimeZoneId = Future<String?> Function();

Future<String?> readDeviceTimeZoneId() async {
  if (!Platform.isAndroid && !Platform.isIOS) {
    return null;
  }
  try {
    return (await FlutterTimezone.getLocalTimezone()).identifier;
  } catch (error) {
    debugPrint('Could not read the device time zone: $error');
    return null;
  }
}
