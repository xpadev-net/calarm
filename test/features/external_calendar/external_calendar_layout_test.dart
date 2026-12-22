import 'package:calarm/core/time/time.dart';
import 'package:calarm/features/external_calendar/domain/external_calendar.dart';
import 'package:calarm/features/external_calendar/domain/external_calendar_layout.dart';
import 'package:flutter_test/flutter_test.dart';

TimedCalendarEvent _event(String id, DateTime start, DateTime end) {
  return TimedCalendarEvent(
    id: id,
    calendarId: 'c',
    title: id,
    color: 0xFF000000,
    startAt: start,
    endAt: end,
  );
}

void main() {
  final range = WeekRange(
    start: CalendarDay(year: 2026, month: 7, day: 8),
    visibleDays: 3,
  );

  List<Object> shape(
    List<TimedCalendarEvent> events, {
    bool continuous = false,
  }) {
    return [
      for (final block in externalCalendarEventBlocks(
        range: range,
        events: events,
        continuous: continuous,
      ))
        (block.dayIndex, block.topMinute, block.durationMinutes),
    ];
  }

  test('splits events at midnight into day columns', () {
    final event = _event(
      'a',
      DateTime(2026, 7, 8, 23),
      DateTime(2026, 7, 9, 1),
    );
    expect(shape([event]), [(0, 1380, 60), (1, 0, 60)]);
    expect(shape([event], continuous: true), [(0, 1380, 120)]);
  });

  test('an event ending at midnight does not touch the next day', () {
    expect(
      shape([_event('a', DateTime(2026, 7, 8, 22), DateTime(2026, 7, 9))]),
      [(0, 1320, 120)],
    );
  });

  test('clips events to the range and drops those outside of it', () {
    final events = [
      _event('before', DateTime(2026, 7, 7, 9), DateTime(2026, 7, 8)),
      _event('long', DateTime(2026, 7, 7), DateTime(2026, 7, 20)),
      _event('after', DateTime(2026, 7, 11), DateTime(2026, 7, 11, 1)),
    ];
    expect(shape(events), [(0, 0, 1440), (1, 0, 1440), (2, 0, 1440)]);
    expect(shape(events, continuous: true), [(0, 0, 4320)]);
  });

  test('zero-length events stay visible, also right before midnight', () {
    final noon = DateTime(2026, 7, 8, 12);
    final late = DateTime(2026, 7, 8, 23, 59);
    expect(shape([_event('a', noon, noon), _event('b', late, late)]), [
      (0, 720, 20),
      (0, 1420, 20),
    ]);
  });

  test('overlapping events share the width, separate ones do not', () {
    DateTime at(int hour) => DateTime(2026, 7, 8, hour);
    final blocks = externalCalendarEventBlocks(
      range: range,
      events: [
        _event('a', at(9), at(12)),
        _event('b', at(9), at(10)),
        _event('c', at(10), at(11)),
        _event('d', at(12), at(13)),
      ],
    );
    expect(
      {for (final b in blocks) b.event.id: (b.laneIndex, b.laneCount)},
      {'a': (0, 2), 'b': (1, 2), 'c': (1, 2), 'd': (0, 1)},
    );
  });
}
