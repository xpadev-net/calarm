import 'dart:math';

import '../../../core/time/time.dart';
import 'external_calendar.dart';

/// The shortest slot an event takes up, so that very short (or zero-length)
/// events stay visible and don't overlap their neighbors when drawn.
const int externalCalendarMinimumBlockMinutes = 20;

class ExternalCalendarEventBlock {
  const ExternalCalendarEventBlock({
    required this.event,
    required this.dayIndex,
    required this.topMinute,
    required this.durationMinutes,
    required this.laneIndex,
    required this.laneCount,
  });

  final TimedCalendarEvent event;
  final int dayIndex;
  final int topMinute;
  final int durationMinutes;
  final int laneIndex;
  final int laneCount;
}

/// Lays out timed events over [range], side by side where they overlap.
///
/// By default every day is its own column and events are split at midnight.
/// With [continuous], the days are stacked in a single column and
/// `topMinute` counts on from the start of [range].
List<ExternalCalendarEventBlock> externalCalendarEventBlocks({
  required WeekRange range,
  required Iterable<ExternalCalendarEvent> events,
  bool continuous = false,
}) {
  final columnCount = continuous ? 1 : range.visibleDays;
  final columnMinutes =
      TimeOfDayMinutes.minutesPerDay * (continuous ? range.visibleDays : 1);
  final columns = List.generate(columnCount, (_) => <_Slot>[]);

  for (final event in events.whereType<TimedCalendarEvent>()) {
    final start = _minuteFrom(range.start, event.startAt);
    final end = max(
      _minuteFrom(range.start, event.endAt),
      // Only a zero-length event needs this, to fall on the day it starts.
      start + 1,
    );
    final first = max(0, _floorDiv(start, columnMinutes));
    final last = min(columnCount - 1, _floorDiv(end - 1, columnMinutes));
    for (var column = first; column <= last; column += 1) {
      final offset = column * columnMinutes;
      final bottom = min(end - offset, columnMinutes);
      final top = min(
        max(start - offset, 0),
        columnMinutes - externalCalendarMinimumBlockMinutes,
      );
      columns[column].add(
        _Slot(
          event,
          top,
          max(bottom, top + externalCalendarMinimumBlockMinutes),
        ),
      );
    }
  }

  return [
    for (var column = 0; column < columnCount; column += 1)
      ..._assignLanes(columns[column], column),
  ];
}

class _Slot {
  _Slot(this.event, this.top, this.bottom);

  final TimedCalendarEvent event;
  final int top;
  final int bottom;
  int lane = 0;
}

List<ExternalCalendarEventBlock> _assignLanes(List<_Slot> slots, int column) {
  slots.sort((left, right) {
    final byTop = left.top.compareTo(right.top);
    return byTop != 0 ? byTop : right.bottom.compareTo(left.bottom);
  });

  final blocks = <ExternalCalendarEventBlock>[];
  final group = <_Slot>[];
  final laneBottoms = <int>[];

  void flush() {
    for (final slot in group) {
      blocks.add(
        ExternalCalendarEventBlock(
          event: slot.event,
          dayIndex: column,
          topMinute: slot.top,
          durationMinutes: slot.bottom - slot.top,
          laneIndex: slot.lane,
          laneCount: laneBottoms.length,
        ),
      );
    }
    group.clear();
    laneBottoms.clear();
  }

  for (final slot in slots) {
    if (laneBottoms.every((bottom) => bottom <= slot.top)) {
      flush();
    }
    final free = laneBottoms.indexWhere((bottom) => bottom <= slot.top);
    if (free == -1) {
      slot.lane = laneBottoms.length;
      laneBottoms.add(slot.bottom);
    } else {
      slot.lane = free;
      laneBottoms[free] = slot.bottom;
    }
    group.add(slot);
  }
  flush();
  return blocks;
}

/// Wall-clock minutes from the start of [origin], matching the grid, where
/// every day is 24 hours tall even across a daylight-saving change.
int _minuteFrom(CalendarDay origin, DateTime dateTime) {
  final days = CalendarDay.fromDateTime(dateTime).differenceInDays(origin);
  return days * TimeOfDayMinutes.minutesPerDay +
      dateTime.hour * TimeOfDayMinutes.minutesPerHour +
      dateTime.minute;
}

int _floorDiv(int value, int divisor) => (value / divisor).floor();
