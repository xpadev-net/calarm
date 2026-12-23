import 'package:calarm/core/platform/fake_native_alarm_gateway.dart';
import 'package:calarm/core/platform/native_alarm_gateway.dart';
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

    test('a ringing alarm blocks a change of zone', () async {
      final row = (await repository.fetchOccurrencesForPlan('plan-1')).first;
      gateway.inventoryRows.add(
        NativeAlarmInventoryRow(
          reservationId: row.reservationId,
          occurrenceId: row.id,
          wakePlanId: row.wakePlanId,
          platformAlarmId: 'ringing-alarm',
          status: NativeAlarmReservationStatus.ringing,
        ),
      );

      final result = await service.editPlan(
        plan().copyWith(timeZoneId: deviceTimeZoneRequest),
      );

      expect(result.isSuccess, isFalse);
      expect(
        (await repository.fetchWakePlan('plan-1'))!.timeZoneId,
        plan().timeZoneId,
      );
      expect(gateway.scheduledRequests, isEmpty);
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

  // Both zones are named, so these hold wherever the tests run.
  group('adopting a zone behind the plan zone', () {
    const tokyo = 'Asia/Tokyo';
    const newYork = 'America/New_York';
    late WakePlanDatabase database;
    late WakePlanRepository repository;
    late FakeNativeAlarmGateway gateway;
    late WakePlanService service;
    late DateTime now;

    WakePlan morning() {
      return plan(repeatRule: RepeatRule.weekly({Weekday.monday})).copyWith(
        targetTime: TimeOfDayMinutes.fromHourMinute(hour: 9, minute: 0),
        timeZoneId: tokyo,
      );
    }

    // 09:00 as entered on a device in New York.
    Future<void> editThere() {
      return service.editPlan(
        morning().copyWith(timeZoneId: deviceTimeZoneRequest),
      );
    }

    final newYorkAlarms = [
      DateTime.utc(2026, 7, 6, 12, 45),
      DateTime.utc(2026, 7, 6, 12, 50),
      DateTime.utc(2026, 7, 6, 12, 55),
      DateTime.utc(2026, 7, 6, 13),
    ];

    setUp(() async {
      database = WakePlanDatabase(NativeDatabase.memory());
      repository = WakePlanRepository(database);
      gateway = FakeNativeAlarmGateway();
      // Sunday in Tokyo, before the plan's Monday.
      now = DateTime.utc(2026, 7, 4, 12).toLocal();
      service = WakePlanService(
        repository: repository,
        nativeAlarmGateway: gateway,
        clock: () => now,
        deviceTimeZoneId: () async => newYork,
        coordinator: WakePlanMutationCoordinator(),
      );
      await service.createPlan(morning());
      gateway.scheduledRequests.clear();
    });

    tearDown(() async {
      await database.close();
    });

    test('registers times that alarms already rung were named by', () async {
      // Five minutes after the Tokyo target, with its reservations still held.
      now = DateTime.utc(2026, 7, 6, 0, 5).toLocal();

      await editThere();

      expect([
        for (final request in gateway.scheduledRequests)
          request.scheduledAt.toUtc(),
      ], newYorkAlarms);
      expect(
        gateway.scheduledRequests.map(
          (request) => request.reservationGeneration,
        ),
        everyElement(greaterThan(0)),
      );
    });

    test('turns on a moved alarm that iOS has never seen', () async {
      gateway.rejectsNonZeroFirstSighting = true;
      final iosService = WakePlanService(
        repository: repository,
        nativeAlarmGateway: gateway,
        clock: () => now,
        deviceTimeZoneId: () async => newYork,
        coverageNoticeLead: const Duration(days: 3),
        coordinator: WakePlanMutationCoordinator(),
      );
      // Monday 08:45 in Tokyo is Sunday 19:45 in New York.
      final instant = DateTime.utc(2026, 7, 5, 23, 45);
      final first = (await repository.fetchOccurrencesForPlan('plan-1'))
          .singleWhere(
            (row) =>
                morning().instantOf(row.scheduledAt).isAtSameMomentAs(instant),
          );
      await iosService.setOccurrenceEnabled(
        wakePlanId: 'plan-1',
        occurrenceId: first.id,
        enabled: false,
      );
      // Entered in New York so that the series keeps the same instants.
      await iosService.editPlan(
        morning().copyWith(
          repeatRule: RepeatRule.weekly({Weekday.sunday}),
          targetTime: TimeOfDayMinutes.fromHourMinute(hour: 20, minute: 0),
          timeZoneId: deviceTimeZoneRequest,
        ),
      );
      final moved = (await repository.fetchOccurrencesForPlan(
        'plan-1',
      )).singleWhere((row) => row.isUserDisabled && row.id != first.id);

      final result = await iosService.setOccurrenceEnabled(
        wakePlanId: 'plan-1',
        occurrenceId: moved.id,
        enabled: true,
      );

      expect(result.status, AlarmOccurrenceToggleStatus.enabled);
      expect(gateway.scheduledRequests.last.occurrenceId, moved.id);
      expect(gateway.scheduledRequests.last.reservationGeneration, 0);
    });

    test('does not turn off another instant with the same numbers', () async {
      final first = (await repository.fetchOccurrencesForPlan('plan-1')).first;
      final turnedOff = await service.setOccurrenceEnabled(
        wakePlanId: 'plan-1',
        occurrenceId: first.id,
        enabled: false,
      );
      expect(turnedOff.status, AlarmOccurrenceToggleStatus.disabled);
      gateway.scheduledRequests.clear();

      await editThere();

      expect([
        for (final request in gateway.scheduledRequests)
          request.scheduledAt.toUtc(),
      ], newYorkAlarms);
    });
  });
}
