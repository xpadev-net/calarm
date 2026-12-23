import 'package:calarm/core/time/time.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DateMinute wallClock(int month, int day, int hour, int minute) {
    return DateMinute(
      day: CalendarDay(year: 2026, month: month, day: day),
      time: TimeOfDayMinutes.fromHourMinute(hour: hour, minute: minute),
    );
  }

  DateTime utcInstant(DateMinute value, String timeZoneId) {
    return instantInZone(value, timeZoneId).toUtc();
  }

  test('reads a wall-clock time in the given zone', () {
    final value = wallClock(7, 6, 7, 0);

    expect(utcInstant(value, 'Asia/Tokyo'), DateTime.utc(2026, 7, 5, 22));
    expect(utcInstant(value, 'America/New_York'), DateTime.utc(2026, 7, 6, 11));
    expect(dateMinuteInZone(DateTime.utc(2026, 7, 5, 22), 'Asia/Tokyo'), value);
  });

  test('moves a time skipped by a forward transition later by the gap', () {
    // 02:00 to 03:00 does not exist.
    expect(
      utcInstant(wallClock(3, 8, 2, 30), 'America/New_York'),
      DateTime.utc(2026, 3, 8, 7, 30),
    );
    // 01:00 to 02:00 does not exist.
    expect(
      utcInstant(wallClock(3, 29, 1, 30), 'Europe/London'),
      DateTime.utc(2026, 3, 29, 1, 30),
    );
  });

  test('takes the first occurrence of a repeated time', () {
    expect(
      utcInstant(wallClock(11, 1, 1, 30), 'America/New_York'),
      DateTime.utc(2026, 11, 1, 5, 30),
    );
    expect(
      utcInstant(wallClock(10, 25, 1, 30), 'Europe/London'),
      DateTime.utc(2026, 10, 25, 0, 30),
    );
  });

  test('uses the device zone for a missing or unknown zone id', () {
    final value = wallClock(7, 6, 7, 0);

    expect(instantInZone(value, null), value.toDateTime());
    expect(instantInZone(value, 'Nowhere/City'), value.toDateTime());
    expect(isKnownTimeZoneId('Nowhere/City'), isFalse);
    expect(isKnownTimeZoneId('Asia/Calcutta'), isTrue);
  });
}
