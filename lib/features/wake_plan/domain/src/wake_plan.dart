import '../../../../core/time/time.dart';
import 'repeat_rule.dart';

enum WakePlanStatus { scheduled, active, finished, skipped, deleted }

/// Zone id of a plan handed to an edit whose days and times were entered in
/// device time. Saving replaces it with the device's zone id; while unknown it
/// reads as the device zone, like any id missing from the database.
const String deviceTimeZoneRequest = '';

const Duration minimumWakePlanInterval = Duration(minutes: 5);
const Duration defaultWakePlanStartOffset = Duration(minutes: 60);
const Duration maximumWakePlanStartOffset = Duration(hours: 3);
const Duration defaultWakePlanInterval = Duration(minutes: 5);
const Duration maximumWakePlanInterval = Duration(minutes: 30);
const String defaultWakePlanSoundId = 'default';
const bool defaultWakePlanVibrationEnabled = true;

class WakePlan {
  factory WakePlan({
    required String id,
    required String title,
    required TimeOfDayMinutes targetTime,
    required Duration startOffset,
    required Duration interval,
    required RepeatRule repeatRule,
    required bool isEnabled,
    required WakePlanStatus status,
    required String soundId,
    required bool vibrationEnabled,
    required DateTime createdAt,
    required DateTime updatedAt,
    bool skipHolidays = false,
    String? timeZoneId,
  }) {
    _validateId(id, 'id');
    _validateTitle(title);
    _validateSoundId(soundId);
    validateWakePlanTiming(startOffset: startOffset, interval: interval);
    if (status == WakePlanStatus.deleted && isEnabled) {
      throw ArgumentError.value(
        isEnabled,
        'isEnabled',
        'deleted plans must not be enabled',
      );
    }

    return WakePlan._(
      id: id,
      title: title,
      targetTime: targetTime,
      startOffset: startOffset,
      interval: interval,
      repeatRule: repeatRule,
      isEnabled: isEnabled,
      status: status,
      // Holiday skip only makes sense for weekday-repeating plans — a
      // one-time plan's date was explicitly chosen by the user, so it must
      // never be silently dropped for landing on a holiday.
      skipHolidays: skipHolidays && repeatRule.type == RepeatType.weekly,
      soundId: soundId,
      vibrationEnabled: vibrationEnabled,
      createdAt: createdAt,
      updatedAt: updatedAt,
      timeZoneId: timeZoneId,
    );
  }

  const WakePlan._({
    required this.id,
    required this.title,
    required this.targetTime,
    required this.startOffset,
    required this.interval,
    required this.repeatRule,
    required this.isEnabled,
    required this.status,
    required this.skipHolidays,
    required this.soundId,
    required this.vibrationEnabled,
    required this.createdAt,
    required this.updatedAt,
    required this.timeZoneId,
  });

  final String id;
  final String title;
  final TimeOfDayMinutes targetTime;
  final Duration startOffset;
  final Duration interval;
  final RepeatRule repeatRule;
  final bool isEnabled;
  final WakePlanStatus status;
  final bool skipHolidays;
  final String soundId;
  final bool vibrationEnabled;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// IANA zone in which this plan's days and times are read. A plan keeps it
  /// for life, so its alarms keep their instants when the device zone changes.
  /// Null means the device's current zone.
  final String? timeZoneId;

  bool get isDeleted => status == WakePlanStatus.deleted;

  /// The instant at which [wallClock] occurs for this plan. Use this, not
  /// [targetAt] or [startAt], to schedule or to compare with the current time.
  DateTime instantOf(DateMinute wallClock) {
    return instantInZone(wallClock, timeZoneId);
  }

  /// The day and time this plan's zone shows at [instant].
  DateMinute wallClockAt(DateTime instant) {
    return dateMinuteInZone(instant, timeZoneId);
  }

  DateTime targetInstant(CalendarDay day) {
    return instantOf(DateMinute(day: day, time: targetTime));
  }

  /// What the device shows when this plan reaches [time], or its target time,
  /// on [day]. Use this for anything the user sees.
  DateMinute deviceWallClock(CalendarDay day, [TimeOfDayMinutes? time]) {
    return DateMinute.fromDateTime(
      instantOf(DateMinute(day: day, time: time ?? targetTime)),
    );
  }

  /// The target wall-clock time on [day] in this plan's own zone.
  DateTime targetAt(CalendarDay day) {
    return day.at(targetTime);
  }

  DateTime startAt(CalendarDay day) {
    return targetStartAt(targetAt: targetAt(day), startOffset: startOffset);
  }

  bool occursOn(CalendarDay day) {
    return !isDeleted &&
        isEnabled &&
        status != WakePlanStatus.finished &&
        repeatRule.includes(day);
  }

  /// Like [occursOn], but also honors [skipHolidays]: a day this plan would
  /// otherwise occur on is excluded when it's in [holidays] and the plan has
  /// holiday-skipping enabled. Anything that decides whether an occurrence
  /// should exist for a day — scheduling, preview, or calendar rendering —
  /// should use this rather than [occursOn] alone, or it'll disagree with
  /// what's actually scheduled once holiday data is known.
  bool occursOnConsideringHolidays(CalendarDay day, Set<CalendarDay> holidays) {
    return occursOn(day) && !(skipHolidays && holidays.contains(day));
  }

  WakePlan copyWith({
    String? id,
    String? title,
    TimeOfDayMinutes? targetTime,
    Duration? startOffset,
    Duration? interval,
    RepeatRule? repeatRule,
    bool? isEnabled,
    WakePlanStatus? status,
    bool? skipHolidays,
    String? soundId,
    bool? vibrationEnabled,
    DateTime? createdAt,
    DateTime? updatedAt,
    String? timeZoneId,
  }) {
    return WakePlan(
      id: id ?? this.id,
      title: title ?? this.title,
      targetTime: targetTime ?? this.targetTime,
      startOffset: startOffset ?? this.startOffset,
      interval: interval ?? this.interval,
      repeatRule: repeatRule ?? this.repeatRule,
      isEnabled: isEnabled ?? this.isEnabled,
      status: status ?? this.status,
      skipHolidays: skipHolidays ?? this.skipHolidays,
      soundId: soundId ?? this.soundId,
      vibrationEnabled: vibrationEnabled ?? this.vibrationEnabled,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      timeZoneId: timeZoneId ?? this.timeZoneId,
    );
  }
}

void validateWakePlanTiming({
  required Duration startOffset,
  required Duration interval,
}) {
  if (startOffset < Duration.zero) {
    throw ArgumentError.value(
      startOffset,
      'startOffset',
      'must not be negative',
    );
  }
  if (interval <= Duration.zero) {
    throw ArgumentError.value(interval, 'interval', 'must be positive');
  }
  if (interval < minimumWakePlanInterval) {
    throw ArgumentError.value(
      interval,
      'interval',
      'must be at least $minimumWakePlanInterval',
    );
  }
  if (startOffset.inMicroseconds % Duration.microsecondsPerMinute != 0) {
    throw ArgumentError.value(
      startOffset,
      'startOffset',
      'must use whole-minute precision',
    );
  }
  if (interval.inMicroseconds % Duration.microsecondsPerMinute != 0) {
    throw ArgumentError.value(
      interval,
      'interval',
      'must use whole-minute precision',
    );
  }
}

void _validateId(String value, String name) {
  if (value.trim().isEmpty) {
    throw ArgumentError.value(value, name, 'must not be blank');
  }
}

void _validateTitle(String value) {
  if (value.trim().isEmpty) {
    throw ArgumentError.value(value, 'title', 'must not be blank');
  }
}

void _validateSoundId(String value) {
  if (value.trim().isEmpty) {
    throw ArgumentError.value(value, 'soundId', 'must not be blank');
  }
}
