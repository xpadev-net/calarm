import '../../../core/time/time.dart';

enum CalendarPermissionStatus { granted, denied, notDetermined, unavailable }

/// A calendar synced to this device (Google, iCloud, ...).
class ExternalCalendar {
  const ExternalCalendar({
    required this.id,
    required this.name,
    required this.accountName,
    required this.isGoogle,
    required this.isVisible,
    required this.color,
  });

  final String id;
  final String name;
  final String accountName;
  final bool isGoogle;

  /// Whether the OS calendar app currently shows this calendar.
  final bool isVisible;

  /// ARGB.
  final int color;
}

sealed class ExternalCalendarEvent {
  const ExternalCalendarEvent({
    required this.id,
    required this.calendarId,
    required this.title,
    required this.color,
  });

  final String id;
  final String calendarId;
  final String title;

  /// ARGB.
  final int color;

  String get displayTitle => title.trim().isEmpty ? '(No title)' : title;
}

class TimedCalendarEvent extends ExternalCalendarEvent {
  const TimedCalendarEvent({
    required super.id,
    required super.calendarId,
    required super.title,
    required super.color,
    required this.startAt,
    required this.endAt,
  });

  final DateTime startAt;
  final DateTime endAt;
}

/// All-day events are calendar dates, not instants: they stay on the same
/// day whatever the device's time zone is.
class AllDayCalendarEvent extends ExternalCalendarEvent {
  const AllDayCalendarEvent({
    required super.id,
    required super.calendarId,
    required super.title,
    required super.color,
    required this.startDay,
    required this.endDayExclusive,
  });

  final CalendarDay startDay;
  final CalendarDay endDayExclusive;

  bool occursOn(CalendarDay day) {
    return day.compareTo(startDay) >= 0 && day.compareTo(endDayExclusive) < 0;
  }
}

class ExternalCalendarSettings {
  const ExternalCalendarSettings({
    this.isEnabled = false,
    this.selectedCalendarIds,
  });

  final bool isEnabled;

  /// Null until the user picks calendars, meaning "every Google calendar the
  /// OS shows" — so a Google account added later is picked up by itself.
  final Set<String>? selectedCalendarIds;
}
