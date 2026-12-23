import 'package:timezone/data/latest_all.dart' as tz_data;
import 'package:timezone/timezone.dart' as tz;

import 'date_minute.dart';

/// Conversion between wall-clock times and instants in an IANA time zone.
///
/// A null [String] zone id, or one the bundled database does not know, means
/// the device's current zone.

bool isKnownTimeZoneId(String timeZoneId) => _locationFor(timeZoneId) != null;

/// The instant at which [wallClock] is read in [timeZoneId], returned as a
/// local [DateTime].
///
/// A wall-clock time skipped by a forward transition moves later by the length
/// of the gap (02:30 becomes 03:30). A wall-clock time repeated by a backward
/// transition means its first occurrence.
DateTime instantInZone(DateMinute wallClock, String? timeZoneId) {
  final location = timeZoneId == null ? null : _locationFor(timeZoneId);
  if (location == null) {
    return wallClock.toDateTime();
  }

  final asUtc = DateTime.utc(
    wallClock.day.year,
    wallClock.day.month,
    wallClock.day.day,
    wallClock.time.hour,
    wallClock.time.minute,
  ).millisecondsSinceEpoch;
  int offsetAt(int instant) => location.timeZone(instant).offset.inMilliseconds;
  // The offsets in force well before and well after a nearby transition.
  const probe = Duration.millisecondsPerDay * 2;
  final offsetBefore = offsetAt(asUtc - probe);
  final offsetAfter = offsetAt(asUtc + probe);
  final matches = [
    for (final offset in {offsetBefore, offsetAfter})
      if (offsetAt(asUtc - offset) == offset) asUtc - offset,
  ]..sort();

  return DateTime.fromMillisecondsSinceEpoch(
    matches.isEmpty ? asUtc - offsetBefore : matches.first,
  );
}

/// The wall-clock time shown in [timeZoneId] at [instant].
DateMinute dateMinuteInZone(DateTime instant, String? timeZoneId) {
  final location = timeZoneId == null ? null : _locationFor(timeZoneId);
  return DateMinute.fromDateTime(
    location == null
        ? instant.toLocal()
        : tz.TZDateTime.from(instant, location),
  );
}

tz.Location? _locationFor(String timeZoneId) {
  if (!tz.timeZoneDatabase.isInitialized) {
    tz_data.initializeTimeZones();
  }
  // Unknown ids are absent from the map; `getLocation` would throw.
  return tz.timeZoneDatabase.locations[timeZoneId];
}
