import 'package:calarm/core/time/time.dart';
import 'package:calarm/features/external_calendar/application/external_calendar_providers.dart';
import 'package:calarm/features/external_calendar/data/device_calendar_gateway.dart';
import 'package:calarm/features/external_calendar/data/external_calendar_settings_repository.dart';
import 'package:calarm/features/external_calendar/domain/external_calendar.dart';
import 'package:calarm/features/external_calendar/presentation/external_calendar_event_layer.dart';
import 'package:calarm/features/external_calendar/presentation/external_calendar_settings_panel.dart';
import 'package:calarm/features/wake_plan/data/wake_plan_data.dart';
import 'package:calarm/features/week_calendar/presentation/week_calendar_grid_widgets.dart';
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
  Object? listError;
  Object? fetchError;
  var calendars = [_calendar('work'), _calendar('hidden', isVisible: false)];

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
  Future<List<ExternalCalendar>> listCalendars() async {
    if (listError case final error?) {
      throw error;
    }
    return calendars;
  }

  @override
  Future<List<ExternalCalendarEvent>> fetchEvents({
    required DateTime start,
    required DateTime end,
    required Set<String> calendarIds,
  }) async {
    fetchedIds.add(calendarIds);
    if (fetchError case final error?) {
      throw error;
    }
    return events;
  }
}

ExternalCalendar _calendar(String id, {bool isVisible = true}) {
  return ExternalCalendar(
    id: id,
    name: 'Calendar $id',
    accountName: 'account',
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

  test('turning on selects the visible calendars', () async {
    await container.read(notifier).setEnabled(true);
    final state = container.read(externalCalendarProvider).requireValue;

    expect(state.isActive, isTrue);
    expect(state.selectedCalendarIds, {'work'});
  });

  test('picks up a calendar added later', () async {
    await container.read(notifier).setEnabled(true);
    gateway.calendars = [...gateway.calendars, _calendar('new')];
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
      container.read(notifier).setCalendarSelected('hidden', true),
      container.read(notifier).setCalendarSelected('work', false),
    ]);

    expect((await repository.fetch()).selectedCalendarIds, {'hidden'});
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

  test('refresh recovers from a failed start', () async {
    await repository.save(const ExternalCalendarSettings(isEnabled: true));
    gateway
      ..status = CalendarPermissionStatus.granted
      ..listError = StateError('provider is down');
    final failed = await container.read(externalCalendarProvider.future);
    expect(failed.loadFailed, isTrue);
    expect(failed.settings.isEnabled, isTrue);

    gateway.listError = null;
    await container.read(notifier).refresh();
    expect(
      container.read(externalCalendarProvider).requireValue.loadFailed,
      isFalse,
    );
    expect(
      container.read(externalCalendarProvider).requireValue.isActive,
      isTrue,
    );
  });

  test('a failed load after turning on is shown, then recovers', () async {
    gateway.listError = StateError('provider is down');
    await container.read(notifier).setEnabled(true);
    final failed = container.read(externalCalendarProvider).requireValue;
    expect(failed.loadFailed, isTrue);
    expect(failed.settings.isEnabled, isTrue);

    gateway.listError = null;
    await container.read(notifier).refresh();
    expect(
      container.read(externalCalendarProvider).requireValue.isActive,
      isTrue,
    );
  });

  test('a failed refresh keeps the loaded calendars', () async {
    await container.read(notifier).setEnabled(true);
    gateway.listError = StateError('provider is down');
    await container.read(notifier).refresh();

    final state = container.read(externalCalendarProvider).requireValue;
    expect(state.loadFailed, isTrue);
    expect(state.selectedCalendarIds, {'work'});

    gateway.listError = null;
    await container.read(notifier).refresh();
    expect(
      container.read(externalCalendarProvider).requireValue.loadFailed,
      isFalse,
    );
  });

  testWidgets('can be turned off after a failed start', (tester) async {
    await repository.save(const ExternalCalendarSettings(isEnabled: true));
    gateway
      ..status = CalendarPermissionStatus.granted
      ..listError = StateError('provider is down');
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: ExternalCalendarSettingsPanel()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Could not load calendars.'), findsOneWidget);
    final toggle = find.byKey(const ValueKey('external-calendar-switch'));
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(find.text('Could not load calendars.'), findsNothing);
    expect((await repository.fetch()).isEnabled, isFalse);
  });

  testWidgets('a day whose events failed to load offers a retry', (
    tester,
  ) async {
    // Starts with nothing selected, so an empty month loads successfully.
    await container.read(notifier).setEnabled(true);
    await container.read(notifier).setCalendarSelected('work', false);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Material(
            // Like the 1-day view, this doesn't stretch its children.
            child: Column(
              children: [
                ExternalCalendarAllDayCell(
                  day: CalendarDay(year: 2026, month: 7, day: 8),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final retry = find.byIcon(Icons.sync_problem);
    expect(retry, findsNothing);

    gateway.fetchError = StateError('provider is down');
    await container.read(notifier).setCalendarSelected('work', true);
    await tester.pumpAndSettle();
    expect(retry, findsOneWidget);
    expect(tester.getSize(find.byType(ExternalCalendarAllDayCell)).width, 800);

    gateway.fetchError = null;
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(retry, findsNothing);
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

  testWidgets('settings offer access again after an OS privacy reset', (
    tester,
  ) async {
    await repository.save(const ExternalCalendarSettings(isEnabled: true));
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(
          home: Scaffold(body: ExternalCalendarSettingsPanel()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(gateway.requestCount, 0);
    await tester.tap(find.text('Allow access'));
    await tester.pumpAndSettle();

    expect(gateway.requestCount, 1);
    expect(find.text('Calendar work'), findsOneWidget);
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
    await tester.tap(find.byKey(const ValueKey('external-calendar-hidden')));
    await tester.pumpAndSettle();

    expect((await repository.fetch()).selectedCalendarIds, {'work', 'hidden'});
  });

  testWidgets('drops a deselected calendar even if reloading fails', (
    tester,
  ) async {
    TimedCalendarEvent event(String calendarId) => TimedCalendarEvent(
      id: calendarId,
      calendarId: calendarId,
      title: 'In $calendarId',
      color: 0xFF336699,
      startAt: DateTime(2026, 7, 8, 9),
      endAt: DateTime(2026, 7, 8, 11),
    );
    gateway.events = [event('work'), event('hidden')];
    await container.read(notifier).setEnabled(true);
    await container.read(notifier).setCalendarSelected('hidden', true);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Stack(
            children: [
              ExternalCalendarEventLayer(
                range: WeekRange(
                  start: CalendarDay(year: 2026, month: 7, day: 8),
                  visibleDays: 1,
                ),
                pixelsPerMinute: 0.4,
                dayWidth: 400,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('In work'), findsOneWidget);
    expect(find.text('In hidden'), findsOneWidget);

    gateway.fetchError = StateError('provider is down');
    await container.read(notifier).setCalendarSelected('work', false);
    await tester.pumpAndSettle();
    expect(find.text('In work'), findsNothing);
    expect(find.text('In hidden'), findsOneWidget);
  });

  testWidgets('tapping all-day events lists every one of them', (tester) async {
    final day = CalendarDay(year: 2026, month: 7, day: 8);
    gateway.events = [
      for (var i = 0; i < 40; i += 1)
        AllDayCalendarEvent(
          id: '$i',
          calendarId: 'work',
          title: 'Event $i',
          color: 0xFF336699,
          startDay: day,
          endDayExclusive: day.addDays(1),
        ),
    ];
    await container.read(notifier).setEnabled(true);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(body: ExternalCalendarAllDayCell(day: day)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Event 0'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Event 39'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('Event 39').hitTestable(), findsOneWidget);
  });

  testWidgets('all-day events fit a narrow day with large text', (
    tester,
  ) async {
    final day = CalendarDay(year: 2026, month: 7, day: 8);
    gateway.events = [
      for (var i = 0; i < 12; i += 1)
        AllDayCalendarEvent(
          id: '$i',
          calendarId: 'work',
          title: 'Trip',
          color: 0xFF336699,
          startDay: day,
          endDayExclusive: day.addDays(1),
        ),
    ];
    await container.read(notifier).setEnabled(true);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: MediaQuery.withClampedTextScaling(
            minScaleFactor: 3,
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 38,
                child: Material(child: ExternalCalendarAllDayCell(day: day)),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final cell = tester.getRect(find.byType(ExternalCalendarAllDayCell));
    expect(tester.getRect(find.text('+11')).bottom, lessThan(cell.bottom));
  });

  testWidgets('1-day view repeats the title on every day of an event', (
    tester,
  ) async {
    gateway.events = [
      TimedCalendarEvent(
        id: '1',
        calendarId: 'work',
        title: 'Conference',
        color: 0xFF336699,
        startAt: DateTime(2026, 7, 7, 9),
        endAt: DateTime(2026, 7, 9, 17),
      ),
    ];
    await container.read(notifier).setEnabled(true);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: WeekCalendarView(
              now: DateTime(2026, 7, 8, 9),
              visibleDays: 1,
              height: 560,
              showExternalEvents: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.bySemanticsLabel(
        'Conference, Tue, Jul 7, 09:00 to Thu, Jul 9, 17:00',
      ),
      findsWidgets,
    );
    final tops = [
      for (final element in find.text('Conference').evaluate())
        tester.getTopLeft(find.byWidget(element.widget)).dy,
    ]..sort();
    expect(tops.length, greaterThanOrEqualTo(2));
    // The second day starts at midnight, 15 hours below 9:00.
    final hour =
        tester.getSize(find.byType(WeekCalendarTimeGrid).first).height / 24;
    expect(tops[1] - tops[0], moreOrLessEquals(15 * hour, epsilon: 0.5));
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
      // Exact labels: each one is a node of its own.
      expect(
        find.bySemanticsLabel('Standup, Wed, Jul 8, 09:00 to 11:00'),
        findsOneWidget,
      );
      expect(
        find.bySemanticsLabel('All day, Wed, Jul 8: Trip, Birthday'),
        findsOneWidget,
      );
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
