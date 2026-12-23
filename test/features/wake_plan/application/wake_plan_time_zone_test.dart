import 'package:calarm/core/platform/fake_native_alarm_gateway.dart';
import 'package:calarm/core/time/time.dart';
import 'package:calarm/features/alarm_ringing/application/alarm_ringing_controller.dart';
import 'package:calarm/features/wake_plan/application/occurrence_planner.dart';
import 'package:calarm/features/wake_plan/application/wake_plan_service.dart';
import 'package:calarm/features/wake_plan/data/wake_plan_data.dart';
import 'package:calarm/features/wake_plan/domain/wake_plan_domain.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

const _tokyo = 'Asia/Tokyo';
const _newYork = 'America/New_York';

WakePlan _plan({
  String? timeZoneId,
  int hour = 7,
  int minute = 0,
  Duration startOffset = const Duration(minutes: 15),
  Duration interval = const Duration(minutes: 5),
  RepeatRule? repeatRule,
}) {
  final createdAt = DateTime.utc(2026, 1, 1);
  return WakePlan(
    id: 'plan-1',
    title: 'Morning',
    targetTime: TimeOfDayMinutes.fromHourMinute(hour: hour, minute: minute),
    startOffset: startOffset,
    interval: interval,
    repeatRule: repeatRule ?? RepeatRule.weekly({Weekday.monday}),
    isEnabled: true,
    status: WakePlanStatus.scheduled,
    soundId: defaultWakePlanSoundId,
    vibrationEnabled: true,
    createdAt: createdAt,
    updatedAt: createdAt,
    timeZoneId: timeZoneId,
  );
}

/// 06:45 to 07:00 in Tokyo on the given July Sunday (UTC) and Monday (JST).
List<DateTime> _tokyoMorning(int utcDay) {
  return [
    DateTime.utc(2026, 7, utcDay, 21, 45),
    DateTime.utc(2026, 7, utcDay, 21, 50),
    DateTime.utc(2026, 7, utcDay, 21, 55),
    DateTime.utc(2026, 7, utcDay, 22),
  ];
}

void main() {
  group('a plan after the device changes time zone', () {
    late WakePlanDatabase database;
    late WakePlanRepository repository;
    late FakeNativeAlarmGateway gateway;
    late WakePlanService service;
    late DateTime now;
    late String deviceTimeZoneId;

    setUp(() async {
      database = WakePlanDatabase(NativeDatabase.memory());
      repository = WakePlanRepository(database);
      gateway = FakeNativeAlarmGateway();
      // Monday 05:00 in Tokyo, still Sunday in New York.
      now = DateTime.utc(2026, 7, 5, 20).toLocal();
      deviceTimeZoneId = _tokyo;
      service = WakePlanService(
        repository: repository,
        nativeAlarmGateway: gateway,
        clock: () => now,
        deviceTimeZoneId: () async => deviceTimeZoneId,
        coordinator: WakePlanMutationCoordinator(),
      );
      await service.createPlan(_plan());
    });

    tearDown(() => database.close());

    List<DateTime> scheduledInstants() => [
      for (final request in gateway.scheduledRequests)
        request.scheduledAt.toUtc(),
    ];

    void travel() {
      deviceTimeZoneId = _newYork;
      gateway.scheduledRequests.clear();
    }

    test('was created in the zone of the device at that time', () async {
      expect((await repository.fetchWakePlan('plan-1'))!.timeZoneId, _tokyo);
      expect(scheduledInstants(), _tokyoMorning(5));
    });

    test('is not rescheduled or cancelled by reconciliation', () async {
      travel();

      final results = await service.reconcileSchedules();

      expect(results.single.status, WakePlanSchedulingStatus.scheduled);
      expect(gateway.scheduledRequests, isEmpty);
      expect(gateway.cancelledOccurrences, isEmpty);
      expect(gateway.cancelledPlans, isEmpty);
    });

    test('keeps its zone for alarms registered later', () async {
      travel();
      now = DateTime.utc(2026, 7, 7).toLocal();

      await service.reconcileSchedules();

      expect(scheduledInstants(), _tokyoMorning(12));
      expect(gateway.cancelledOccurrences, isEmpty);
    });

    test('keeps its zone when edited', () async {
      travel();

      // The edit sheet builds a new plan object without a zone.
      await service.editPlan(_plan(hour: 8));

      expect((await repository.fetchWakePlan('plan-1'))!.timeZoneId, _tokyo);
      expect(scheduledInstants(), [
        for (final instant in _tokyoMorning(5))
          instant.add(const Duration(hours: 1)),
      ]);
    });

    test('can still be turned off after travelling east of its zone', () async {
      // A New York plan on a Tokyo device, Monday 05:00 in New York.
      await database.close();
      database = WakePlanDatabase(NativeDatabase.memory());
      repository = WakePlanRepository(database);
      // The plan below reuses the occurrence ids of the one from setUp.
      gateway = FakeNativeAlarmGateway();
      deviceTimeZoneId = _newYork;
      now = DateTime.utc(2026, 7, 6, 9).toLocal();
      service = WakePlanService(
        repository: repository,
        nativeAlarmGateway: gateway,
        clock: () => now,
        deviceTimeZoneId: () async => deviceTimeZoneId,
        coordinator: WakePlanMutationCoordinator(),
      );
      final created = await service.createPlan(_plan());
      expect(created.status, WakePlanSchedulingStatus.scheduled);
      deviceTimeZoneId = _tokyo;
      final occurrence = (await repository.fetchOccurrencesForPlan(
        'plan-1',
      )).first;

      final result = await service.setOccurrenceEnabled(
        wakePlanId: 'plan-1',
        occurrenceId: occurrence.id,
        enabled: false,
      );

      expect(result.status, AlarmOccurrenceToggleStatus.disabled);
    });

    test('keeps its zone when creation is retried', () async {
      travel();

      await service.createPlan(_plan());

      expect((await repository.fetchWakePlan('plan-1'))!.timeZoneId, _tokyo);
    });

    test('can be dismissed when it rings', () async {
      travel();
      now = DateTime.utc(2026, 7, 5, 22, 5).toLocal();
      final controller = AlarmRingingController(
        store: AlarmRingingRepositoryStore(repository),
        nativeAlarmGateway: gateway,
        coordinator: WakePlanMutationCoordinator(),
        clock: () => now,
      );

      final snapshot = await controller.loadCurrentRinging();

      expect(
        snapshot!.currentOccurrence.scheduledAt.time,
        TimeOfDayMinutes.fromHourMinute(hour: 7, minute: 0),
      );
      expect(
        await controller.dismissCurrent(snapshot.currentOccurrence.id),
        AlarmDismissResult.dismissed,
      );
    });

    test('expires from history by its own zone', () async {
      await service.editPlan(
        _plan(
          repeatRule: RepeatRule.oneTime(
            CalendarDay(year: 2026, month: 7, day: 6),
          ),
        ),
      );

      expect(
        await repository.fetchWakePlans(
          now: DateTime.utc(2026, 7, 5, 22, 29).toLocal(),
        ),
        hasLength(1),
      );
      expect(
        await repository.fetchWakePlans(
          now: DateTime.utc(2026, 7, 5, 22, 30).toLocal(),
        ),
        isEmpty,
      );
    });
  });

  group('occurrences around a daylight saving transition', () {
    List<DateTime> instants({
      required int month,
      required int day,
      required int hour,
      required int minute,
      required Duration startOffset,
      required Duration interval,
    }) {
      final date = CalendarDay(year: 2026, month: month, day: day);
      final plan = _plan(
        timeZoneId: _newYork,
        hour: hour,
        minute: minute,
        startOffset: startOffset,
        interval: interval,
        repeatRule: RepeatRule.oneTime(date),
      );
      final result = const OccurrencePlanner().plan(
        wakePlan: plan,
        startDay: date,
        endExclusive: date.addDays(1),
        now: DateTime.utc(2026),
      );
      return [
        for (final occurrence in result.schedulingCandidates)
          plan.instantOf(occurrence.scheduledAt).toUtc(),
      ];
    }

    test('skips the times a forward transition removes', () {
      expect(
        instants(
          month: 3,
          day: 8,
          hour: 3,
          minute: 0,
          startOffset: const Duration(minutes: 60),
          interval: const Duration(minutes: 15),
        ),
        [
          DateTime.utc(2026, 3, 8, 6),
          DateTime.utc(2026, 3, 8, 6, 15),
          DateTime.utc(2026, 3, 8, 6, 30),
          DateTime.utc(2026, 3, 8, 6, 45),
          DateTime.utc(2026, 3, 8, 7),
        ],
      );
    });

    test('moves a skipped target later by the gap', () {
      expect(
        instants(
          month: 3,
          day: 8,
          hour: 2,
          minute: 30,
          startOffset: const Duration(minutes: 60),
          interval: const Duration(minutes: 30),
        ),
        [
          DateTime.utc(2026, 3, 8, 6, 30),
          DateTime.utc(2026, 3, 8, 7),
          DateTime.utc(2026, 3, 8, 7, 30),
        ],
      );
    });

    test('rings a repeated time only the first time', () {
      expect(
        instants(
          month: 11,
          day: 1,
          hour: 1,
          minute: 30,
          startOffset: const Duration(minutes: 30),
          interval: const Duration(minutes: 15),
        ),
        [
          DateTime.utc(2026, 11, 1, 5),
          DateTime.utc(2026, 11, 1, 5, 15),
          DateTime.utc(2026, 11, 1, 5, 30),
        ],
      );
    });
  });

  test('a version 6 database gains the time zone column', () async {
    final raw = sqlite3.openInMemory();
    final before = WakePlanDatabase(
      NativeDatabase.opened(raw, closeUnderlyingOnClose: false),
    );
    await before.customSelect('SELECT 1').get();
    await before.close();
    raw
      ..execute('ALTER TABLE wake_plan_rows DROP COLUMN time_zone_id')
      ..execute('PRAGMA user_version = 6');

    final after = WakePlanDatabase(NativeDatabase.opened(raw));
    addTearDown(after.close);
    final repository = WakePlanRepository(after);
    await repository.saveWakePlan(_plan(timeZoneId: _tokyo));

    expect((await repository.fetchWakePlan('plan-1'))!.timeZoneId, _tokyo);
  });
}
