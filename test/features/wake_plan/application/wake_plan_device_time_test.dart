import 'package:calarm/core/platform/fake_native_alarm_gateway.dart';
import 'package:calarm/core/time/time.dart';
import 'package:calarm/features/wake_plan/application/wake_plan_service.dart';
import 'package:calarm/features/wake_plan/data/wake_plan_data.dart';
import 'package:calarm/features/wake_plan/domain/wake_plan_domain.dart';
import 'package:calarm/features/week_calendar/presentation/week_calendar_format.dart';
import 'package:calarm/features/week_calendar/week_calendar.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

// The device zone of these tests is whatever the machine running them uses, so
// times are chosen in device time and read back in a zone far ahead of it.
const _planZone = 'Pacific/Kiritimati';

void main() {
  // 23:30 on a Monday on the device, the next day in the plan's zone.
  final deviceTarget = DateTime(2026, 7, 6, 23, 30);
  final deviceDay = CalendarDay.fromDateTime(deviceTarget);
  final planTarget = dateMinuteInZone(deviceTarget, _planZone);

  WakePlan plan({RepeatRule? repeatRule}) {
    final createdAt = DateTime.utc(2026, 1, 1);
    return WakePlan(
      id: 'plan-1',
      title: 'Morning',
      targetTime: planTarget.time,
      startOffset: const Duration(minutes: 15),
      interval: const Duration(minutes: 5),
      repeatRule:
          repeatRule ??
          RepeatRule.weekly({
            Weekday.fromDateTimeValue(planTarget.day.weekday),
          }),
      isEnabled: true,
      status: WakePlanStatus.scheduled,
      soundId: defaultWakePlanSoundId,
      vibrationEnabled: true,
      createdAt: createdAt,
      updatedAt: createdAt,
      timeZoneId: _planZone,
    );
  }

  test('the calendar shows a plan on the day and time of the device', () {
    final block = weekCalendarWakePlanBlocks(
      week: WeekRange(start: deviceDay, visibleDays: 1),
      wakePlans: [plan()],
    ).single;

    expect(block.day, deviceDay);
    expect(block.startAt, DateTime(2026, 7, 6, 23, 15));
    expect(block.targetAt, deviceTarget);
    expect(block.targetDay, planTarget.day);
    expect(weekCalendarWakePlanBlockLabel(block), startsWith('23:30\n'));
  });

  group('editing after travelling', () {
    late WakePlanDatabase database;
    late WakePlanRepository repository;
    late FakeNativeAlarmGateway gateway;
    late WakePlanService service;

    setUp(() async {
      database = WakePlanDatabase(NativeDatabase.memory());
      repository = WakePlanRepository(database);
      gateway = FakeNativeAlarmGateway();
      service = WakePlanService(
        repository: repository,
        nativeAlarmGateway: gateway,
        clock: () => DateTime(2026, 7, 5, 12),
        // Unknown, so a plan adopting the device zone follows the machine's.
        deviceTimeZoneId: () async => null,
        coordinator: WakePlanMutationCoordinator(),
      );
      await service.createPlan(plan());
      gateway.scheduledRequests.clear();
    });

    tearDown(() async {
      await database.close();
    });

    test('rings at the time entered on the device', () async {
      final nextWeek = planTarget.day.addDays(7);
      await service.skipOccurrence(wakePlan: plan(), day: nextWeek);
      gateway.scheduledRequests.clear();

      // What the edit sheet hands over after the time is changed to 22:00.
      await service.editPlan(
        plan(repeatRule: RepeatRule.weekly({Weekday.monday})).copyWith(
          targetTime: TimeOfDayMinutes.fromHourMinute(hour: 22, minute: 0),
          timeZoneId: deviceTimeZoneRequest,
        ),
      );

      expect(
        gateway.scheduledRequests.map((request) => request.targetAt).toSet(),
        {DateTime(2026, 7, 6, 22)},
      );
      final exception = (await repository.fetchExceptionsForPlan(
        'plan-1',
      )).single;
      expect(exception.originalDay, deviceDay.addDays(7));
    });

    Future<AlarmOccurrence> turnOffFirstAlarm() async {
      final row = (await repository.fetchOccurrencesForPlan('plan-1'))
          .singleWhere(
            (row) =>
                plan().instantOf(row.scheduledAt) ==
                DateTime(2026, 7, 6, 23, 15),
          );
      final result = await service.setOccurrenceEnabled(
        wakePlanId: 'plan-1',
        occurrenceId: row.id,
        enabled: false,
      );
      expect(result.status, AlarmOccurrenceToggleStatus.disabled);
      gateway.scheduledRequests.clear();
      return row;
    }

    test('keeps an alarm turned off at its instant', () async {
      await turnOffFirstAlarm();

      await service.editPlan(
        plan(repeatRule: RepeatRule.weekly({Weekday.monday})).copyWith(
          targetTime: TimeOfDayMinutes.fromHourMinute(hour: 23, minute: 25),
          timeZoneId: deviceTimeZoneRequest,
        ),
      );

      expect(
        gateway.scheduledRequests.map((request) => request.scheduledAt).toSet(),
        {
          DateTime(2026, 7, 6, 23, 10),
          DateTime(2026, 7, 6, 23, 20),
          DateTime(2026, 7, 6, 23, 25),
        },
      );
    });

    test('does not turn off another instant with the same numbers', () async {
      final turnedOff = await turnOffFirstAlarm();

      // The device time entered reads like the old plan zone time did.
      await service.editPlan(
        plan().copyWith(timeZoneId: deviceTimeZoneRequest),
      );

      expect(
        gateway.scheduledRequests.map((request) => request.scheduledAt),
        contains(turnedOff.scheduledAt.toDateTime()),
      );
    });

    test('keeps the old zone when the new one cannot be saved', () async {
      final skipped = planTarget.day.addDays(7);
      await service.skipOccurrence(wakePlan: plan(), day: skipped);
      gateway.scheduledRequests.clear();
      // Fails after the plan is written and the old exception removed.
      await database.customStatement(
        'CREATE TRIGGER fail_exception '
        'BEFORE INSERT ON wake_plan_occurrence_exception_rows '
        "BEGIN SELECT RAISE(ABORT, 'failure'); END",
      );

      await expectLater(
        service.editPlan(
          plan(repeatRule: RepeatRule.weekly({Weekday.monday})).copyWith(
            targetTime: TimeOfDayMinutes.fromHourMinute(hour: 22, minute: 0),
            timeZoneId: deviceTimeZoneRequest,
          ),
        ),
        throwsA(anything),
      );

      expect((await repository.fetchWakePlan('plan-1'))!.timeZoneId, _planZone);
      expect(
        (await repository.fetchExceptionsForPlan('plan-1')).single.originalDay,
        skipped,
      );
      expect(
        gateway.scheduledRequests.map((request) => request.targetAt).toSet(),
        {deviceTarget},
      );
    });

    test('keeps its instants when saved in its own zone', () async {
      await service.editPlan(plan().copyWith(soundId: 'other'));

      expect((await repository.fetchWakePlan('plan-1'))!.timeZoneId, _planZone);
      expect(
        gateway.scheduledRequests.map((request) => request.targetAt).toSet(),
        {deviceTarget},
      );
    });
  });
}
