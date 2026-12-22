import 'package:calarm/core/time/time.dart';
import 'package:calarm/features/external_calendar/data/device_calendar_gateway.dart';
import 'package:calarm/features/external_calendar/domain/external_calendar.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('net.xpadev.calarm/device_calendar');
  const gateway = MethodChannelDeviceCalendarGateway();

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('decodes timed and all-day events', () async {
    final start = DateTime(2026, 7, 8, 9);
    MethodCall? received;
    messenger.setMockMethodCallHandler(channel, (call) async {
      received = call;
      return [
        {
          'id': '1',
          'calendarId': 'c',
          'title': 'Meeting',
          'color': -65536,
          'allDay': false,
          'startMillis': start.millisecondsSinceEpoch,
          'endMillis': start.millisecondsSinceEpoch + 3600000,
        },
        {
          'id': '2',
          'calendarId': 'c',
          'title': '',
          'color': 0x0000FF,
          'allDay': true,
          'startDay': 1,
          'endDayExclusive': 3,
        },
      ];
    });

    final events = await gateway.fetchEvents(
      start: start,
      end: start.add(const Duration(days: 1)),
      calendarIds: {'c'},
    );

    expect(received!.arguments, {
      'startMillis': start.millisecondsSinceEpoch,
      'endMillis': start.millisecondsSinceEpoch + 86400000,
      'calendarIds': ['c'],
    });
    final timed = events[0] as TimedCalendarEvent;
    expect(timed.startAt, start);
    expect(timed.endAt, DateTime(2026, 7, 8, 10));
    expect(timed.color, 0xFFFF0000);
    final allDay = events[1] as AllDayCalendarEvent;
    expect(allDay.displayTitle, '(No title)');
    expect(allDay.color, 0xFF0000FF);
    expect(allDay.occursOn(CalendarDay(year: 1970, month: 1, day: 1)), isFalse);
    expect(allDay.occursOn(CalendarDay(year: 1970, month: 1, day: 3)), isTrue);
    expect(allDay.occursOn(CalendarDay(year: 1970, month: 1, day: 4)), isFalse);
  });

  test('reports unavailable where the channel is not implemented', () async {
    expect(
      await gateway.requestPermission(),
      CalendarPermissionStatus.unavailable,
    );
  });
}
