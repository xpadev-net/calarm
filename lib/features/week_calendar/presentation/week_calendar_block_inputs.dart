import '../../../core/time/time.dart';
import '../../wake_plan/domain/wake_plan_domain.dart';

/// A shallow snapshot of the collections that drive wake-plan block layout,
/// used to decide whether a memoized block computation is still valid.
///
/// Callers may mutate the collections they pass down in place (for example a
/// parent that does `plans.add(plan)` inside `setState`), so identity of the
/// collections alone is not a safe cache key. The snapshot copies the
/// collections and [matches] compares their current contents element by
/// element, which is O(plans + exceptions) — far cheaper than recomputing
/// every plan's occurrences.
class WeekCalendarBlockInputs {
  WeekCalendarBlockInputs({
    required Iterable<WakePlan> wakePlans,
    required Set<CalendarDay> holidays,
    required Map<String, List<WakePlanOccurrenceException>>
    exceptionsByWakePlanId,
  }) : _wakePlans = List<WakePlan>.of(wakePlans),
       _holidays = Set<CalendarDay>.of(holidays),
       _exceptions = {
         for (final entry in exceptionsByWakePlanId.entries)
           entry.key: List<WakePlanOccurrenceException>.of(entry.value),
       };

  final List<WakePlan> _wakePlans;
  final Set<CalendarDay> _holidays;
  final Map<String, List<WakePlanOccurrenceException>> _exceptions;

  bool matches({
    required Iterable<WakePlan> wakePlans,
    required Set<CalendarDay> holidays,
    required Map<String, List<WakePlanOccurrenceException>>
    exceptionsByWakePlanId,
  }) {
    if (_wakePlans.length != wakePlans.length) {
      return false;
    }
    var index = 0;
    for (final plan in wakePlans) {
      if (!identical(_wakePlans[index], plan)) {
        return false;
      }
      index += 1;
    }
    if (_holidays.length != holidays.length ||
        !_holidays.containsAll(holidays)) {
      return false;
    }
    if (_exceptions.length != exceptionsByWakePlanId.length) {
      return false;
    }
    for (final entry in exceptionsByWakePlanId.entries) {
      final snapshot = _exceptions[entry.key];
      if (snapshot == null || snapshot.length != entry.value.length) {
        return false;
      }
      for (var i = 0; i < snapshot.length; i += 1) {
        if (!identical(snapshot[i], entry.value[i])) {
          return false;
        }
      }
    }
    return true;
  }
}
