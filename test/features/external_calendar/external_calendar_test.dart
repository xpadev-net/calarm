import 'package:calarm/core/time/time.dart';
import 'package:calarm/features/external_calendar/application/external_calendar_providers.dart';
import 'package:calarm/features/external_calendar/data/device_calendar_gateway.dart';
import 'package:calarm/features/external_calendar/data/external_calendar_settings_repository.dart';
import 'package:calarm/features/external_calendar/domain/external_calendar.dart';
import 'package:calarm/features/external_calendar/presentation/external_calendar_settings_panel.dart';
import 'package:calarm/features/wake_plan/data/wake_plan_data.dart';
import 'package:calarm/features/week_calendar/week_calendar.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeGateway implements DeviceCalendarGateway {
  var status = CalendarPermissionStatus.notDetermined;
  var answer = CalendarPermissionStatus.granted;
  var requestCount = 0;
  var openSettingsCount = 0;
  final fetchedIds = <Set<String>>[];
  var events = <ExternalCalendarEvent>[];
  var calendars = [
    _calendar('work', isGoogle: true),
    _calendar('hidden', isGoogle: true, isVisible: false),
    _calendar('icloud'),
  ];

  @override
  Future<CalendarPermissionStatus> getPermissionStatus() async => status;

  @override
  Future<CalendarPermissionStatus> requestPermission() async {
    requestCount += 1;
    return status = answer;
  }

  @override
  Future<void> openSettings() async => openSettingsCount += 1;

  @override
  Future<List<ExternalCalendar>> listCalendars() async => calendars;

  @override
  Future<List<ExternalCalendarEvent>> fetchEvents({
    required DateTime start,
    required DateTime end,
    required Set<String> calendarIds,
  }) async {
    fetchedIds.add(calendarIds);
    return events;
  }
}

ExternalCalendar _calendar(
  String id, {
  bool isGoogle = false,
  bool isVisible = true,
}) {
  return ExternalCalendar(
    id: id,
    name: 'Calendar $id',
    accountName: 'account',
    isGoogle: isGoogle,
    isVisible: isVisible,
    color: 0xFF336699,
  );
}

void main() {
  late WakePlanDatabase database;
  late ExternalCalendarSettingsRepository repository;
  late _FakeGateway gateway;
  late ProviderContainer container;

  ProviderContainer createContainer() => ProviderContainer(
    overrides: [
      externalCalendarSettingsRepositoryProvider.overrideWith(
        (ref) async => repository,
      ),
      deviceCalendarGatewayProvider.overrideWithValue(gateway),
    ],
  );

  setUp(() {
    database = WakePlanDatabase(NativeDatabase.memory());
    repository = ExternalCalendarSettingsRepository(database);
    gateway = _FakeGateway();
    container = createContainer();
  });

  tearDown(() async {
    container.dispose();
    await database.close();
  });

  final notifier = externalCalendarProvider.notifier;

  test('never asks for access until it is turned on', () async {
    final state = await container.read(externalCalendarProvider.future);
    await container.read(notifier).refresh();

    expect(state.isActive, isFalse);
    expect(gateway.requestCount, 0);
  });

  test('turning on selects the visible Google calendars', () async {
    await container.read(notifier).setEnabled(true);
    final state = container.read(externalCalendarProvider).requireValue;

    expect(state.isActive, isTrue);
    expect(state.selectedCalendarIds, {'work'});
  });

  test('picks up a Google calendar added later', () async {
    await container.read(notifier).setEnabled(true);
    gateway.calendars = [
      ...gateway.calendars,
      _calendar('new', isGoogle: true),
    ];
    await container.read(notifier).refresh();

    final state = container.read(externalCalendarProvider).requireValue;
    expect(state.selectedCalendarIds, {'work', 'new'});
  });

  test('the selection survives a restart, even when empty', () async {
    await container.read(notifier).setEnabled(true);
    await container.read(notifier).setCalendarSelected('work', false);
    container.dispose();
    container = createContainer();

    final state = await container.read(externalCalendarProvider.future);
    expect(state.isActive, isTrue);
    expect(state.selectedCalendarIds, isEmpty);
  });

  test('quick selection changes build on each other', () async {
    await container.read(notifier).setEnabled(true);
    await Future.wait([
      container.read(notifier).setCalendarSelected('icloud', true),
      container.read(notifier).setCalendarSelected('work', false),
    ]);

    expect((await repository.fetch()).selectedCalendarIds, {'icloud'});
  });

  test('refresh fetches the events again', () async {
    await container.read(notifier).setEnabled(true);
    final month = externalCalendarMonthEventsProvider((year: 2026, month: 7));
    container.listen(month, (_, _) {});
    await container.read(month.future);
    await container.read(notifier).refresh();
    await container.read(month.future);

    expect(gateway.fetchedIds, [
      {'work'},
      {'work'},
    ]);
  });

  test('a denial is forgotten once access was granted elsewhere', () async {
    gateway.answer = CalendarPermissionStatus.denied;
    await container.read(notifier).setEnabled(true);
    await container.read(notifier).refresh();
    expect(
      container.read(externalCalendarProvider).requireValue.permission,
      CalendarPermissionStatus.denied,
    );

    gateway.status = CalendarPermissionStatus.granted;
    await container.read(notifier).refresh();
    final state = container.read(externalCalendarProvider).requireValue;
    expect(state.permission, CalendarPermissionStatus.notDetermined);
    expect(state.isActive, isFalse);
  });

  testWidgets('settings explain a denied permission', (tester) async {
    gateway.answer = CalendarPermissionStatus.denied;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: ExternalCalendarSettingsPanel()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('external-calendar-switch')));
    await tester.pumpAndSettle();

    expect(find.textContaining('Calendar access is off'), findsOneWidget);
    expect((await repository.fetch()).isEnabled, isFalse);
    await tester.tap(find.text('Open app settings'));
    expect(gateway.openSettingsCount, 1);
  });

  testWidgets('settings list calendars once turned on', (tester) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: ExternalCalendarSettingsPanel()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('external-calendar-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('external-calendar-icloud')));
    await tester.pumpAndSettle();

    expect((await repository.fetch()).selectedCalendarIds, {'work', 'icloud'});
  });

  for (final visibleDays in [1, 3, 7]) {
    testWidgets('$visibleDays-day view shows events and stays tappable', (
      tester,
    ) async {
      final day = CalendarDay(year: 2026, month: 7, day: 8);
      gateway.events = [
        TimedCalendarEvent(
          id: '1',
          calendarId: 'work',
          title: 'Standup',
          color: 0xFF336699,
          startAt: DateTime(2026, 7, 8, 9),
          endAt: DateTime(2026, 7, 8, 11),
        ),
        for (final title in ['Trip', 'Birthday'])
          AllDayCalendarEvent(
            id: title,
            calendarId: 'work',
            title: title,
            color: 0xFF336699,
            startDay: day,
            endDayExclusive: day.addDays(1),
          ),
      ];
      await container.read(notifier).setEnabled(true);

      WeekCalendarTapTarget? tapped;
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            home: Scaffold(
              body: WeekCalendarView(
                now: DateTime(2026, 7, 8, 9),
                visibleDays: visibleDays,
                height: 560,
                showExternalEvents: true,
                onTargetTap: (target, _) => tapped = target,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Standup'), findsOneWidget);
      expect(find.text('Trip'), findsOneWidget);
      expect(find.text('+1'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Near the top: the block's center is exactly on the 10:00 line.
      await tester.tapAt(
        tester.getTopLeft(find.text('Standup')) + const Offset(10, 10),
      );
      await tester.pumpAndSettle();
      expect(tapped?.day, day);
      expect(tapped?.time.hour, 9);
    });
  }
}
