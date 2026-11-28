import 'package:calarm/core/time/time.dart';
import 'package:calarm/features/wake_plan/domain/wake_plan_domain.dart';
import 'package:calarm/features/week_calendar/presentation/week_calendar_block_inputs.dart';
import 'package:flutter_test/flutter_test.dart';

final _monday = CalendarDay(year: 2026, month: 7, day: 6);
final _tuesday = CalendarDay(year: 2026, month: 7, day: 7);

WakePlan _plan(String id) {
  final now = DateTime(2026, 7, 1, 12);
  return WakePlan(
    id: id,
    title: id,
    targetTime: TimeOfDayMinutes.fromHourMinute(hour: 7, minute: 0),
    startOffset: const Duration(minutes: 60),
    interval: const Duration(minutes: 5),
    repeatRule: RepeatRule.oneTime(_monday),
    isEnabled: true,
    status: WakePlanStatus.scheduled,
    soundId: 'default',
    vibrationEnabled: true,
    createdAt: now,
    updatedAt: now,
  );
}

WakePlanOccurrenceException _skip(String planId, CalendarDay day) {
  final now = DateTime(2026, 7, 1, 12);
  return WakePlanOccurrenceException(
    wakePlanId: planId,
    originalDay: day,
    type: WakePlanOccurrenceExceptionType.skipped,
    createdAt: now,
    updatedAt: now,
  );
}

void main() {
  test('matches unchanged inputs and detects in-place mutation', () {
    final planA = _plan('a');
    final plans = <WakePlan>[planA];
    final holidays = <CalendarDay>{_tuesday};
    final exceptions = <String, List<WakePlanOccurrenceException>>{
      'a': [_skip('a', _monday)],
    };

    final inputs = WeekCalendarBlockInputs(
      wakePlans: plans,
      holidays: holidays,
      exceptionsByWakePlanId: exceptions,
    );

    bool matches() => inputs.matches(
      wakePlans: plans,
      holidays: holidays,
      exceptionsByWakePlanId: exceptions,
    );

    expect(matches(), isTrue);

    plans.add(_plan('b'));
    expect(matches(), isFalse);
    plans.removeLast();
    expect(matches(), isTrue);

    plans[0] = _plan('a');
    expect(matches(), isFalse);
    plans[0] = planA;
    expect(matches(), isTrue);

    holidays.add(_monday);
    expect(matches(), isFalse);
    holidays.remove(_monday);
    expect(matches(), isTrue);

    exceptions['a']!.add(_skip('a', _tuesday));
    expect(matches(), isFalse);
    exceptions['a']!.removeLast();
    expect(matches(), isTrue);

    exceptions['b'] = const [];
    expect(matches(), isFalse);
  });
}
