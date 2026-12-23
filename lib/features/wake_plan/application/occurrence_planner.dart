import '../../../core/time/time.dart';
import '../domain/wake_plan_domain.dart';

class OccurrencePlanner {
  const OccurrencePlanner();

  static const int _defaultWeeklyLookaheadDays = 7;
  static const int _holidayAwareWeeklyLookaheadDays = 21;

  OccurrencePlan plan({
    required WakePlan wakePlan,
    required CalendarDay startDay,
    required CalendarDay endExclusive,
    required DateTime now,
    Set<CalendarDay> holidays = const {},
    Iterable<WakePlanOccurrenceException> exceptions = const [],
  }) {
    if (endExclusive.compareTo(startDay) < 0) {
      throw ArgumentError.value(
        endExclusive,
        'endExclusive',
        'must be on or after startDay',
      );
    }

    final exceptionsByOriginalDay = {
      for (final exception in exceptions) exception.originalDay: exception,
    };

    final wakeInstances = <WakeInstanceDraft>[];
    final previewOccurrences = <AlarmOccurrenceDraft>[];
    final schedulingCandidates = <AlarmOccurrenceDraft>[];
    var windowHadException = false;

    for (
      var day = startDay;
      day.compareTo(endExclusive) < 0;
      day = day.addDays(1)
    ) {
      if (!_occursOn(wakePlan, day, holidays)) {
        continue;
      }
      if (exceptionsByOriginalDay.containsKey(day)) {
        windowHadException = true;
        continue;
      }

      final wakeInstance = _buildWakeInstance(wakePlan, day);
      wakeInstances.add(wakeInstance);
      previewOccurrences.addAll(wakeInstance.occurrences);
      schedulingCandidates.addAll(
        wakeInstance.occurrences.where((occurrence) {
          return !wakePlan.instantOf(occurrence.scheduledAt).isBefore(now);
        }),
      );
    }

    if (schedulingCandidates.isEmpty &&
        wakePlan.repeatRule.type == RepeatType.weekly &&
        wakePlan.isEnabled &&
        !wakePlan.isDeleted &&
        wakePlan.status != WakePlanStatus.finished &&
        !windowHadException) {
      final nextDay = _nextWeeklyDay(
        wakePlan: wakePlan,
        startDay: endExclusive,
        now: now,
        holidays: holidays,
        exceptionsByOriginalDay: exceptionsByOriginalDay,
      );
      if (nextDay != null) {
        final wakeInstance = _buildWakeInstance(wakePlan, nextDay);
        wakeInstances.add(wakeInstance);
        schedulingCandidates.addAll(
          wakeInstance.occurrences.where((occurrence) {
            return !wakePlan.instantOf(occurrence.scheduledAt).isBefore(now);
          }),
        );
      }
    }

    for (final exception in exceptions) {
      if (!exception.isMoved) {
        continue;
      }
      final movedInstance = _buildWakeInstance(
        wakePlan,
        exception.movedToDay!,
        overrideTargetTime: exception.movedToTargetTime,
      );
      wakeInstances.add(movedInstance);
      previewOccurrences.addAll(movedInstance.occurrences);
      schedulingCandidates.addAll(
        movedInstance.occurrences.where((occurrence) {
          return !wakePlan.instantOf(occurrence.scheduledAt).isBefore(now);
        }),
      );
    }

    return OccurrencePlan(
      wakeInstances: wakeInstances,
      previewOccurrences: previewOccurrences,
      schedulingCandidates: schedulingCandidates,
    );
  }

  /// The alarms of [wakePlan] for [day], whether or not they are still ahead.
  WakeInstanceDraft wakeInstanceFor(
    WakePlan wakePlan,
    CalendarDay day, {
    TimeOfDayMinutes? overrideTargetTime,
  }) =>
      _buildWakeInstance(wakePlan, day, overrideTargetTime: overrideTargetTime);

  WakeInstanceDraft _buildWakeInstance(
    WakePlan wakePlan,
    CalendarDay day, {
    TimeOfDayMinutes? overrideTargetTime,
  }) {
    final targetTime = overrideTargetTime ?? wakePlan.targetTime;
    // A target skipped by a time zone transition moves to the time that
    // replaces it.
    final targetAt = wakePlan.wallClockAt(
      wakePlan.instantOf(DateMinute(day: day, time: targetTime)),
    );
    final startsAt = wakePlan.wallClockAt(
      targetStartAt(
        targetAt: wakePlan.instantOf(targetAt),
        startOffset: wakePlan.startOffset,
      ),
    );
    final intervalMinutes = wakePlan.interval.inMinutes;
    final occurrences = <AlarmOccurrenceDraft>[];

    for (
      var scheduledAt = startsAt;
      scheduledAt.compareTo(targetAt) < 0;
      scheduledAt = scheduledAt.addMinutes(intervalMinutes)
    ) {
      // Wall-clock times skipped by a transition never happen. Keeping them
      // would shift them past the following ones, possibly past the target.
      if (wakePlan.wallClockAt(wakePlan.instantOf(scheduledAt)) !=
          scheduledAt) {
        continue;
      }
      occurrences.add(
        AlarmOccurrenceDraft(wakePlanId: wakePlan.id, scheduledAt: scheduledAt),
      );
    }

    if (occurrences.isEmpty || occurrences.last.scheduledAt != targetAt) {
      occurrences.add(
        AlarmOccurrenceDraft(wakePlanId: wakePlan.id, scheduledAt: targetAt),
      );
    }

    return WakeInstanceDraft(
      wakePlanId: wakePlan.id,
      targetDay: day,
      startsAt: startsAt,
      targetAt: targetAt,
      occurrences: occurrences,
    );
  }

  CalendarDay? _nextWeeklyDay({
    required WakePlan wakePlan,
    required CalendarDay startDay,
    required DateTime now,
    required Set<CalendarDay> holidays,
    required Map<CalendarDay, WakePlanOccurrenceException>
    exceptionsByOriginalDay,
  }) {
    final lookaheadDays = wakePlan.skipHolidays
        ? _holidayAwareWeeklyLookaheadDays
        : _defaultWeeklyLookaheadDays;
    for (var offset = 0; offset <= lookaheadDays; offset += 1) {
      final day = startDay.addDays(offset);
      if (_occursOn(wakePlan, day, holidays) &&
          !exceptionsByOriginalDay.containsKey(day) &&
          !wakePlan.targetInstant(day).isBefore(now)) {
        return day;
      }
    }
    return null;
  }

  bool _occursOn(
    WakePlan wakePlan,
    CalendarDay day,
    Set<CalendarDay> holidays,
  ) {
    return wakePlan.occursOnConsideringHolidays(day, holidays);
  }
}

class OccurrencePlan {
  OccurrencePlan({
    required Iterable<WakeInstanceDraft> wakeInstances,
    required Iterable<AlarmOccurrenceDraft> previewOccurrences,
    required Iterable<AlarmOccurrenceDraft> schedulingCandidates,
  }) : wakeInstances = List.unmodifiable(wakeInstances),
       previewOccurrences = List.unmodifiable(previewOccurrences),
       schedulingCandidates = List.unmodifiable(schedulingCandidates);

  final List<WakeInstanceDraft> wakeInstances;
  final List<AlarmOccurrenceDraft> previewOccurrences;
  final List<AlarmOccurrenceDraft> schedulingCandidates;

  int get previewCount => previewOccurrences.length;

  int get schedulingCandidateCount => schedulingCandidates.length;
}

class WakeInstanceDraft {
  WakeInstanceDraft({
    required this.wakePlanId,
    required this.targetDay,
    required this.startsAt,
    required this.targetAt,
    required Iterable<AlarmOccurrenceDraft> occurrences,
  }) : occurrences = List.unmodifiable(occurrences);

  final String wakePlanId;
  final CalendarDay targetDay;
  final DateMinute startsAt;
  final DateMinute targetAt;
  final List<AlarmOccurrenceDraft> occurrences;
}

class AlarmOccurrenceDraft {
  const AlarmOccurrenceDraft({
    required this.wakePlanId,
    required this.scheduledAt,
  });

  final String wakePlanId;
  final DateMinute scheduledAt;
}
