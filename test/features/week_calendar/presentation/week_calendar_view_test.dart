import 'dart:ui' show PointerDeviceKind;

import 'package:calarm/core/time/time.dart';
import 'package:calarm/features/week_calendar/week_calendar.dart';
import 'package:calarm/features/wake_plan/domain/wake_plan_domain.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'renders date header, time axis, and empty calendar grid without copy',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WeekCalendarView(now: DateTime(2026, 7, 8, 7, 30)),
          ),
        ),
      );

      expect(find.text('Sun'), findsOneWidget);
      expect(find.text('Mon'), findsOneWidget);
      expect(find.text('Wed'), findsOneWidget);
      expect(find.text('05:00'), findsOneWidget);
      expect(find.text('24:00'), findsOneWidget);
      expect(find.text('No wake plans scheduled for this week'), findsNothing);
      expect(find.byType(CustomPaint), findsWidgets);
    },
  );

  testWidgets('scrolls the current week near the current time after layout', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WeekCalendarView(now: DateTime(2026, 7, 8, 7, 30)),
        ),
      ),
    );
    await tester.pump();

    final scrollView = tester.widget<SingleChildScrollView>(
      find.byType(SingleChildScrollView),
    );

    expect(scrollView.controller, isNotNull);
    expect(scrollView.controller!.offset, 324);
  });

  testWidgets('now-only updates preserve the current page and scroll offset', (
    tester,
  ) async {
    var now = DateTime(2026, 7, 8, 7, 30);
    late StateSetter updateHarness;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              updateHarness = setState;
              return WeekCalendarView(now: now);
            },
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.drag(find.byType(PageView), const Offset(-600, 0));
    await tester.pumpAndSettle();
    final pageController = tester
        .widget<PageView>(find.byType(PageView))
        .controller!;
    final visibleScrollView = find.byType(SingleChildScrollView).hitTestable();
    final scrollController = tester
        .widget<SingleChildScrollView>(visibleScrollView)
        .controller!;
    scrollController.jumpTo(700);
    await tester.pump();
    final pageBefore = pageController.page;
    final offsetBefore = scrollController.offset;

    updateHarness(() {
      now = DateTime(2026, 7, 8, 7, 31);
    });
    await tester.pump();

    expect(pageController.page, pageBefore);
    expect(scrollController.offset, offsetBefore);
    expect(
      tester.widget<WeekCalendarView>(find.byType(WeekCalendarView)).now,
      now,
    );
  });

  testWidgets(
    'non-current initial range is deterministic and resume request recenters once',
    (tester) async {
      var now = DateTime(2026, 7, 8, 5, 30);
      var recenterRequest = 0;
      late StateSetter updateHarness;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                updateHarness = setState;
                return WeekCalendarView(
                  now: now,
                  initialWeek: WeekRange(
                    start: CalendarDay(year: 2026, month: 7, day: 1),
                  ),
                  recenterRequest: recenterRequest,
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      var pageController = tester
          .widget<PageView>(find.byType(PageView))
          .controller!;
      var scrollController = tester
          .widget<SingleChildScrollView>(
            find.byType(SingleChildScrollView).hitTestable(),
          )
          .controller!;
      expect(pageController.page, 10000);
      expect(scrollController.offset, 184);

      scrollController.jumpTo(600);
      now = DateTime(2026, 7, 15, 18);
      updateHarness(() {
        recenterRequest += 1;
      });
      await tester.pumpAndSettle();

      pageController = tester
          .widget<PageView>(find.byType(PageView))
          .controller!;
      scrollController = tester
          .widget<SingleChildScrollView>(
            find.byType(SingleChildScrollView).hitTestable(),
          )
          .controller!;
      expect(pageController.page, 10002);
      expect(scrollController.offset, 912);

      scrollController.jumpTo(600);
      updateHarness(() {
        now = DateTime(2026, 7, 15, 18, 1);
      });
      await tester.pump();

      expect(pageController.page, 10002);
      expect(scrollController.offset, 600);
    },
  );

  testWidgets(
    'consecutive recenters to an already-mounted page each land on their '
    'own fresh target, not the previous request\'s',
    (tester) async {
      var now = DateTime(2026, 7, 8, 5, 30);
      var recenterRequest = 0;
      late StateSetter updateHarness;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                updateHarness = setState;
                return WeekCalendarView(
                  now: now,
                  recenterRequest: recenterRequest,
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      final scrollController = tester
          .widget<SingleChildScrollView>(
            find.byType(SingleChildScrollView).hitTestable(),
          )
          .controller!;

      // Same calendar day both times, so both recenters target the same,
      // already-mounted week page rather than creating a fresh one.
      now = DateTime(2026, 7, 8, 9, 0);
      updateHarness(() {
        recenterRequest += 1;
      });
      await tester.pumpAndSettle();

      scrollController.jumpTo(0);
      now = DateTime(2026, 7, 8, 15, 0);
      updateHarness(() {
        recenterRequest += 1;
      });
      await tester.pumpAndSettle();

      final expectedOffset = initialWeekCalendarScrollTarget(
        week: currentCalendarRange(now, visibleDays: DateTime.daysPerWeek),
        now: now,
        pixelsPerMinute: 56 / TimeOfDayMinutes.minutesPerHour,
      ).offset;
      expect(scrollController.offset, expectedOffset);
    },
  );

  testWidgets('resume page uses the one-day stride for a 3-day width', (
    tester,
  ) async {
    var recenterRequest = 0;
    late StateSetter updateHarness;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              updateHarness = setState;
              return WeekCalendarView(
                now: DateTime(2026, 7, 8, 18),
                initialWeek: WeekRange(
                  start: CalendarDay(year: 2026, month: 7, day: 1),
                  visibleDays: 3,
                ),
                recenterRequest: recenterRequest,
              );
            },
          ),
        ),
      ),
    );
    await tester.pump();

    updateHarness(() {
      recenterRequest += 1;
    });
    await tester.pumpAndSettle();

    final pageController = tester
        .widget<PageView>(find.byType(PageView))
        .controller!;
    final scrollController = tester
        .widget<SingleChildScrollView>(
          find.byType(SingleChildScrollView).hitTestable(),
        )
        .controller!;
    // July 8 is 7 days after the July 1 initial range, and a 3-day width
    // pages by a single day, so the resume page is 7 pages in (not the
    // 2 pages a 3-day stride would have produced).
    expect(pageController.page, 10007);
    expect(scrollController.offset, 912);
  });

  for (final testCase in [
    (
      // A 3-day width routes through `_ContinuousDayPager`, which pages by
      // one day and starts its own page numbering at `_initialPage(4000) +
      // _leftmostOffset(1)`, unlike the 7-day view's shared `PageView`
      // (whose own `_initialPage` is 10000). The three-day gap between the
      // initial range and "now" lands three pages past that base.
      name: 'three-day',
      visibleDays: 3,
      start: CalendarDay(year: 2026, month: 7, day: 9),
      expectedPage: 4003,
    ),
    (
      name: 'seven-day',
      visibleDays: DateTime.daysPerWeek,
      start: CalendarDay(year: 2026, month: 7, day: 5),
      expectedPage: 10000,
    ),
  ]) {
    testWidgets('${testCase.name} midnight tick after resume never recenters', (
      tester,
    ) async {
      var now = DateTime(2026, 7, 11, 23, 59);
      var recenterRequest = 0;
      late StateSetter updateHarness;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                updateHarness = setState;
                return WeekCalendarView(
                  now: now,
                  initialWeek: WeekRange(
                    start: testCase.start,
                    visibleDays: testCase.visibleDays,
                  ),
                  visibleDays: testCase.visibleDays,
                  recenterRequest: recenterRequest,
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      updateHarness(() {
        recenterRequest += 1;
      });
      await tester.pumpAndSettle();

      final pageController = tester
          .widget<PageView>(find.byType(PageView))
          .controller!;
      final scrollController = tester
          .widget<SingleChildScrollView>(
            find.byType(SingleChildScrollView).hitTestable(),
          )
          .controller!;
      scrollController.jumpTo(600);
      await tester.pump();

      updateHarness(() {
        now = DateTime(2026, 7, 12);
      });
      await tester.pump();

      expect(pageController.page, testCase.expectedPage);
      expect(scrollController.offset, 600);
    });
  }

  testWidgets(
    'converts a grid tap into a calendar day and zoom-appropriate time',
    (tester) async {
      WeekCalendarTapTarget? selected;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WeekCalendarView(
              now: DateTime(2026, 7, 8, 7, 30),
              initialWeek: WeekRange(
                start: CalendarDay(year: 2026, month: 7, day: 6),
              ),
              onTargetTap: (target, week) => selected = target,
            ),
          ),
        ),
      );

      final gridFinder = find.byType(CustomPaint).last;
      final gridTopLeft = tester.getTopLeft(gridFinder);
      final gridSize = tester.getSize(gridFinder);
      await tester.tapAt(
        Offset(
          gridTopLeft.dx + (gridSize.width / DateTime.daysPerWeek * 2.5),
          gridTopLeft.dy + (gridSize.height / 24 * 7) + 3,
        ),
      );
      await tester.pump();

      expect(selected, isNotNull);
      expect(selected!.day, CalendarDay(year: 2026, month: 7, day: 8));
      // Default hourHeight (56) is below the 30-minute snap threshold, so
      // taps snap to the nearest whole hour.
      expect(
        selected!.time,
        TimeOfDayMinutes.fromHourMinute(hour: 7, minute: 0),
      );
    },
  );

  testWidgets(
    'shows a tap preview cell on tap-down and clears it after the tap',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WeekCalendarView(
              now: DateTime(2026, 7, 8, 7, 30),
              initialWeek: WeekRange(
                start: CalendarDay(year: 2026, month: 7, day: 6),
              ),
            ),
          ),
        ),
      );

      final previewFinder = find.byKey(
        const ValueKey('week-calendar-tap-preview-cell'),
      );
      expect(previewFinder, findsNothing);

      final tapSurface = find
          .byWidgetPredicate(
            (widget) => widget is GestureDetector && widget.onTapUp != null,
          )
          .first;
      final size = tester.getSize(tapSurface);
      final gestureDetector = tester.widget<GestureDetector>(tapSurface);
      final localPosition = Offset(size.width / 2, size.height * 7 / 24);

      gestureDetector.onTapDown!(TapDownDetails(localPosition: localPosition));
      await tester.pump();
      expect(previewFinder, findsOneWidget);

      gestureDetector.onTapCancel!();
      await tester.pump();
      expect(previewFinder, findsNothing);

      gestureDetector.onTapDown!(TapDownDetails(localPosition: localPosition));
      await tester.pump();
      expect(previewFinder, findsOneWidget);

      gestureDetector.onTapUp!(
        TapUpDetails(
          localPosition: localPosition,
          kind: PointerDeviceKind.touch,
        ),
      );
      await tester.pump();
      expect(previewFinder, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a tap that rounds to next-day midnight creates its draft on the '
      'previewed (last visible) day, not the invisible next one', (
    tester,
  ) async {
    WeekCalendarTapTarget? selected;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WeekCalendarView(
            now: DateTime(2026, 7, 8, 7, 30),
            initialWeek: WeekRange(
              start: CalendarDay(year: 2026, month: 7, day: 6),
            ),
            onTargetTap: (target, week) => selected = target,
          ),
        ),
      ),
    );

    final tapSurface = find
        .byWidgetPredicate(
          (widget) => widget is GestureDetector && widget.onTapUp != null,
        )
        .first;
    final size = tester.getSize(tapSurface);
    // Bottom-right corner: last visible day, bottom row (rounds to
    // next-day midnight, which is one day past the visible week).
    final localPosition = Offset(size.width - 1, size.height);

    final gestureDetector = tester.widget<GestureDetector>(tapSurface);
    gestureDetector.onTapDown!(TapDownDetails(localPosition: localPosition));
    await tester.pump();
    final previewRect = tester.getRect(
      find.byKey(const ValueKey('week-calendar-tap-preview-cell')),
    );

    gestureDetector.onTapUp!(
      TapUpDetails(localPosition: localPosition, kind: PointerDeviceKind.touch),
    );
    await tester.pump();

    expect(selected, isNotNull);
    expect(selected!.day, CalendarDay(year: 2026, month: 7, day: 12));
    expect(selected!.time.hour, 23);
    final surfaceRect = tester.getRect(tapSurface);
    expect(surfaceRect.contains(previewRect.center), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a preview crossing midnight shows a continuation on the next day, '
    'matching the draft that tap release creates',
    (tester) async {
      WeekCalendarTapTarget? selected;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WeekCalendarView(
              now: DateTime(2026, 7, 8, 7, 30),
              initialWeek: WeekRange(
                start: CalendarDay(year: 2026, month: 7, day: 6),
              ),
              draftDuration: const Duration(minutes: 90),
              onTargetTap: (target, week) => selected = target,
            ),
          ),
        ),
      );

      final tapSurface = find
          .byWidgetPredicate(
            (widget) => widget is GestureDetector && widget.onTapUp != null,
          )
          .first;
      final size = tester.getSize(tapSurface);
      // Day index 2 (July 8, the third of 7 visible days), at 23:00 — a
      // 90-minute duration from there crosses into July 9, which is still
      // visible, so the preview should show a continuation there.
      final localPosition = Offset(
        size.width * 2.5 / 7,
        size.height * 1380 / 1440,
      );

      final gestureDetector = tester.widget<GestureDetector>(tapSurface);
      gestureDetector.onTapDown!(TapDownDetails(localPosition: localPosition));
      await tester.pump();

      expect(
        find.byKey(const ValueKey('week-calendar-tap-preview-cell')),
        findsOneWidget,
      );
      expect(
        find.byKey(
          const ValueKey('week-calendar-tap-preview-cell-continuation-3'),
        ),
        findsOneWidget,
      );

      gestureDetector.onTapUp!(
        TapUpDetails(
          localPosition: localPosition,
          kind: PointerDeviceKind.touch,
        ),
      );
      await tester.pump();

      expect(selected, isNotNull);
      expect(selected!.day, CalendarDay(year: 2026, month: 7, day: 8));
      expect(
        selected!.time,
        TimeOfDayMinutes.fromHourMinute(hour: 23, minute: 0),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('renders a wake plan block label and hides the empty state', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WeekCalendarView(
            now: DateTime(2026, 7, 8, 7, 30),
            initialWeek: WeekRange(
              start: CalendarDay(year: 2026, month: 7, day: 6),
            ),
            wakePlans: [
              buildPlan(
                id: 'plan-1',
                targetDay: CalendarDay(year: 2026, month: 7, day: 8),
                targetTime: TimeOfDayMinutes.fromHourMinute(hour: 7, minute: 0),
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.text('No wake plans scheduled for this week'), findsNothing);
    expect(
      find.text('07:00\n06:00-07:00\nEvery 5 min\n13 alarms'),
      findsOneWidget,
    );
  });

  testWidgets('routes a block tap to the wake plan detail event', (
    tester,
  ) async {
    WeekCalendarWakePlanTapTarget? selected;
    final plan = buildPlan(
      id: 'plan-1',
      targetDay: CalendarDay(year: 2026, month: 7, day: 8),
      targetTime: TimeOfDayMinutes.fromHourMinute(hour: 7, minute: 0),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WeekCalendarView(
            now: DateTime(2026, 7, 8, 7, 30),
            initialWeek: WeekRange(
              start: CalendarDay(year: 2026, month: 7, day: 6),
            ),
            wakePlans: [plan],
            onWakePlanTap: (target) => selected = target,
          ),
        ),
      ),
    );

    await tester.tap(find.text('07:00\n06:00-07:00\nEvery 5 min\n13 alarms'));
    await tester.pump();

    expect(selected, isNotNull);
    expect(selected!.wakePlan, plan);
    expect(selected!.targetDay, CalendarDay(year: 2026, month: 7, day: 8));
    expect(selected!.targetAt, DateTime(2026, 7, 8, 7));
  });

  testWidgets('one-day view scrolls, pinches, and taps from a plan block', (
    tester,
  ) async {
    var hourHeight = 52.0;
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => WeekCalendarView(
              now: DateTime(2026, 7, 8, 7, 30),
              visibleDays: 1,
              hourHeight: hourHeight,
              onHourHeightChanged: (value) {
                setState(() => hourHeight = value);
              },
              onWakePlanTap: (_) => taps += 1,
              wakePlans: [
                buildPlan(
                  id: 'plan-1',
                  targetDay: CalendarDay(year: 2026, month: 7, day: 8),
                  targetTime: TimeOfDayMinutes.fromHourMinute(
                    hour: 7,
                    minute: 0,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final block = find.text('07:00\n06:00-07:00\nEvery 5 min\n13 alarms');
    final scrollController = tester
        .widget<CustomScrollView>(
          find.byWidgetPredicate((widget) => widget is CustomScrollView),
        )
        .controller!;

    await tester.tap(block);
    await tester.pumpAndSettle();
    expect(taps, 1);

    final center = tester.getCenter(block);
    final first = await tester.createGesture(pointer: 51);
    final second = await tester.createGesture(pointer: 52);
    await first.down(center - const Offset(20, 0));
    await second.down(center + const Offset(20, 0));
    await first.moveTo(center - const Offset(80, 0));
    await second.moveTo(center + const Offset(80, 0));
    await tester.pump();
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    expect(hourHeight, greaterThan(52));

    final offset = scrollController.offset;
    // The zoom keeps the focal minute in place, so this is still on the block.
    await tester.dragFrom(center, const Offset(0, -100));
    await tester.pumpAndSettle();
    expect(scrollController.offset, greaterThan(offset));
    expect(taps, 1);
  });

  testWidgets('renders an outlined cross-midnight draft with both handles', (
    tester,
  ) async {
    final draft = WeekCalendarDraft(
      id: 'draft-1',
      startAt: DateTime(2026, 7, 8, 23, 30),
      endAt: DateTime(2026, 7, 9, 0, 30),
      createdAt: DateTime(2026, 7, 8, 5, 30),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WeekCalendarView(
            now: DateTime(2026, 7, 8, 7, 30),
            initialWeek: WeekRange(
              start: CalendarDay(year: 2026, month: 7, day: 6),
            ),
            draft: draft,
          ),
        ),
      ),
    );

    expect(
      find.byKey(const ValueKey('week-calendar-draft-start-handle')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('week-calendar-draft-end-handle')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('week-calendar-draft-segment-draft-1-2')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('week-calendar-draft-segment-draft-1-3')),
      findsOneWidget,
    );
  });

  testWidgets('publishes draft times and supports screen-reader adjustments', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    var draft = WeekCalendarDraft(
      id: 'accessible-draft',
      startAt: DateTime(2026, 7, 8, 10),
      endAt: DateTime(2026, 7, 8, 11),
      createdAt: DateTime(2026, 7, 8, 5, 30),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => WeekCalendarView(
              now: DateTime(2026, 7, 8, 7, 30),
              initialWeek: WeekRange(
                start: CalendarDay(year: 2026, month: 7, day: 6),
              ),
              draft: draft,
              onDraftChanged: (value) => setState(() => draft = value),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final body = find.byKey(
      const ValueKey('week-calendar-draft-body-semantics-accessible-draft'),
    );
    expect(
      tester.getSemantics(body),
      matchesSemantics(
        label: 'Wake plan draft',
        value: 'Start 2026-07-08 10:00, end 2026-07-08 11:00',
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
        hasIncreaseAction: true,
        hasDecreaseAction: true,
      ),
    );
    expect(
      tester
          .getSemantics(body)
          .getSemanticsData()
          .hasAction(SemanticsAction.customAction),
      isTrue,
    );
    final bodyNodeBeforeIncrease = tester.getSemantics(body);
    bodyNodeBeforeIncrease.owner!.performAction(
      bodyNodeBeforeIncrease.id,
      SemanticsAction.increase,
    );
    await tester.pump();
    expect(draft.startAt, DateTime(2026, 7, 8, 10, 5));
    expect(draft.endAt, DateTime(2026, 7, 8, 11, 5));

    final bodyNode = tester.getSemantics(body);
    final nextDayAction = CustomSemanticsAction.getIdentifier(
      const CustomSemanticsAction(label: 'Move to next day'),
    );
    bodyNode.owner!.performAction(
      bodyNode.id,
      SemanticsAction.customAction,
      nextDayAction,
    );
    await tester.pump();
    expect(draft.startAt, DateTime(2026, 7, 9, 10, 5));
    expect(draft.endAt, DateTime(2026, 7, 9, 11, 5));

    final bodyNodeAfterMove = tester.getSemantics(body);
    bodyNodeAfterMove.owner!.performAction(
      bodyNodeAfterMove.id,
      SemanticsAction.customAction,
      nextDayAction,
    );
    await tester.pump();
    expect(draft.startAt, DateTime(2026, 7, 10, 10, 5));
    expect(draft.endAt, DateTime(2026, 7, 10, 11, 5));

    final bodyNodeAfterSecondMove = tester.getSemantics(body);
    bodyNodeAfterSecondMove.owner!.performAction(
      bodyNodeAfterSecondMove.id,
      SemanticsAction.increase,
    );
    await tester.pump();
    expect(draft.startAt, DateTime(2026, 7, 10, 10, 10));
    expect(draft.endAt, DateTime(2026, 7, 10, 11, 10));

    final startHandle = find.byKey(
      const ValueKey('week-calendar-draft-start-handle-semantics'),
    );
    expect(
      tester.getSemantics(startHandle),
      matchesSemantics(
        label: 'Wake plan start',
        value: '2026-07-10 10:10',
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
        hasIncreaseAction: true,
        hasDecreaseAction: true,
      ),
    );
    final startNode = tester.getSemantics(startHandle);
    startNode.owner!.performAction(startNode.id, SemanticsAction.decrease);
    await tester.pump();
    expect(draft.startAt, DateTime(2026, 7, 10, 10, 5));

    final endHandle = find.byKey(
      const ValueKey('week-calendar-draft-end-handle-semantics'),
    );
    expect(
      tester.getSemantics(endHandle),
      matchesSemantics(
        label: 'Wake plan end',
        value: '2026-07-10 11:10',
        hasEnabledState: true,
        isEnabled: true,
        isFocusable: true,
        hasIncreaseAction: true,
        hasDecreaseAction: true,
      ),
    );
    final endNode = tester.getSemantics(endHandle);
    endNode.owner!.performAction(endNode.id, SemanticsAction.increase);
    await tester.pump();
    expect(draft.endAt, DateTime(2026, 7, 10, 11, 15));
    semantics.dispose();
  });

  testWidgets('keyboard moves and resizes a draft in five-minute steps', (
    tester,
  ) async {
    var draft = WeekCalendarDraft(
      id: 'keyboard-draft',
      startAt: DateTime(2026, 7, 8, 10),
      endAt: DateTime(2026, 7, 8, 11),
      createdAt: DateTime(2026, 7, 8, 5, 30),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => WeekCalendarView(
              now: DateTime(2026, 7, 8, 7, 30),
              initialWeek: WeekRange(
                start: CalendarDay(year: 2026, month: 7, day: 6),
              ),
              draft: draft,
              onDraftChanged: (value) => setState(() => draft = value),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey('week-calendar-draft-body-keyboard-draft-2')),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(draft.startAt, DateTime(2026, 7, 8, 9, 55));
    expect(draft.endAt, DateTime(2026, 7, 8, 10, 55));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(draft.startAt, DateTime(2026, 7, 9, 9, 55));
    expect(draft.endAt, DateTime(2026, 7, 9, 10, 55));
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Wake plan draft');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pump();
    expect(draft.startAt, DateTime(2026, 7, 10, 9, 55));
    expect(draft.endAt, DateTime(2026, 7, 10, 10, 55));
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(draft.startAt, DateTime(2026, 7, 10, 9, 50));
    expect(draft.endAt, DateTime(2026, 7, 10, 10, 50));
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Wake plan draft');

    await tester.tap(
      find.byKey(const ValueKey('week-calendar-draft-start-handle')),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(draft.startAt, DateTime(2026, 7, 10, 9, 55));

    await tester.tap(
      find.byKey(const ValueKey('week-calendar-draft-end-handle')),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(draft.endAt, DateTime(2026, 7, 10, 10, 45));
  });

  testWidgets('cross-day body drag restores one-finger vertical scrolling', (
    tester,
  ) async {
    var draft = WeekCalendarDraft(
      id: 'cross-day-draft',
      startAt: DateTime(2026, 7, 8, 23, 30),
      endAt: DateTime(2026, 7, 9, 0, 30),
      createdAt: DateTime(2026, 7, 8, 5, 30),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => WeekCalendarView(
              now: DateTime(2026, 7, 8, 23, 30),
              initialWeek: WeekRange(
                start: CalendarDay(year: 2026, month: 7, day: 6),
              ),
              draft: draft,
              onDraftChanged: (value) => setState(() => draft = value),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final body = find.byKey(
      const ValueKey('week-calendar-draft-body-cross-day-draft-2'),
    );
    final dayWidth = tester.getSize(find.byType(CustomPaint).last).width / 7;
    await _rawDragFrom(
      tester,
      tester.getCenter(body),
      Offset(dayWidth, 0),
      pointer: 71,
    );
    expect(draft.startAt, DateTime(2026, 7, 9, 23, 30));
    expect(draft.endAt, DateTime(2026, 7, 10, 0, 30));

    final scrollController = tester
        .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
        .controller!;
    scrollController.jumpTo(600);
    await tester.pump();
    final surface = find.byKey(const ValueKey('week-calendar-pinch-surface'));
    await tester.dragFrom(
      tester.getTopLeft(surface) + const Offset(24, 200),
      const Offset(0, -80),
    );
    await tester.pumpAndSettle();

    expect(scrollController.offset, greaterThan(600));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'cross-midnight single-handle segments keep body drag and dot resize',
    (tester) async {
      var draft = WeekCalendarDraft(
        id: 'single-handle-cross-midnight-draft',
        startAt: DateTime(2026, 7, 8, 23, 30),
        endAt: DateTime(2026, 7, 9, 0, 30),
        createdAt: DateTime(2026, 7, 8, 5, 30),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 390,
                child: StatefulBuilder(
                  builder: (context, setState) => WeekCalendarView(
                    now: DateTime(2026, 7, 8, 23, 30),
                    initialWeek: WeekRange(
                      start: CalendarDay(year: 2026, month: 7, day: 6),
                    ),
                    draft: draft,
                    onDraftChanged: (value) => setState(() => draft = value),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final dayWidth = tester.getSize(find.byType(CustomPaint).last).width / 7;
      final scrollController = tester
          .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
          .controller!;
      Finder body(int dayIndex) => find.byKey(
        ValueKey(
          'week-calendar-draft-body-single-handle-cross-midnight-draft-'
          '$dayIndex',
        ),
      );

      await _rawDragFrom(
        tester,
        tester.getRect(body(2)).center,
        Offset(dayWidth, 0),
        pointer: 73,
      );
      expect(draft.startAt, DateTime(2026, 7, 9, 23, 30));
      expect(draft.endAt, DateTime(2026, 7, 10, 0, 30));

      scrollController.jumpTo(0);
      await tester.pump();
      await _rawDragFrom(
        tester,
        tester.getRect(body(4)).center,
        Offset(-dayWidth, 0),
        pointer: 74,
      );
      expect(draft.startAt, DateTime(2026, 7, 8, 23, 30));
      expect(draft.endAt, DateTime(2026, 7, 9, 0, 30));

      scrollController.jumpTo(scrollController.position.maxScrollExtent);
      await tester.pump();
      final startBodyRect = tester.getRect(body(2));
      final startVisualCenter = Offset(
        startBodyRect.left + 12,
        startBodyRect.top,
      );
      final startDotPoint = startVisualCenter + const Offset(0, 1);
      final startHandleRect = tester.getRect(
        find.byKey(const ValueKey('week-calendar-draft-start-handle')),
      );
      expect(startBodyRect.contains(startDotPoint), isTrue);
      expect(startHandleRect.contains(startDotPoint), isTrue);
      expect((startDotPoint - startVisualCenter).distance, lessThan(6));
      await _rawDragFrom(
        tester,
        startDotPoint,
        const Offset(0, 5),
        pointer: 75,
      );
      expect(draft.startAt, DateTime(2026, 7, 8, 23, 35));
      expect(draft.endAt, DateTime(2026, 7, 9, 0, 30));

      scrollController.jumpTo(0);
      await tester.pump();
      final endBodyRect = tester.getRect(body(3));
      final endVisualCenter = Offset(
        endBodyRect.right - 12,
        endBodyRect.bottom,
      );
      final endDotPoint = endVisualCenter - const Offset(0, 1);
      final endHandleRect = tester.getRect(
        find.byKey(const ValueKey('week-calendar-draft-end-handle')),
      );
      expect(endBodyRect.contains(endDotPoint), isTrue);
      expect(endHandleRect.contains(endDotPoint), isTrue);
      expect((endDotPoint - endVisualCenter).distance, lessThan(6));
      await _rawDragFrom(tester, endDotPoint, const Offset(0, 5), pointer: 76);
      expect(draft.startAt, DateTime(2026, 7, 8, 23, 35));
      expect(draft.endAt, DateTime(2026, 7, 9, 0, 35));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cancelled cross-day body drag restores vertical scrolling', (
    tester,
  ) async {
    var draft = WeekCalendarDraft(
      id: 'cancelled-cross-day-draft',
      startAt: DateTime(2026, 7, 8, 23, 30),
      endAt: DateTime(2026, 7, 9, 0, 30),
      createdAt: DateTime(2026, 7, 8, 5, 30),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => WeekCalendarView(
              now: DateTime(2026, 7, 8, 23, 30),
              initialWeek: WeekRange(
                start: CalendarDay(year: 2026, month: 7, day: 6),
              ),
              draft: draft,
              onDraftChanged: (value) => setState(() => draft = value),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final body = find.byKey(
      const ValueKey('week-calendar-draft-body-cancelled-cross-day-draft-2'),
    );
    final dayWidth = tester.getSize(find.byType(CustomPaint).last).width / 7;
    final gesture = await tester.createGesture(pointer: 72);
    final start = tester.getCenter(body);
    await gesture.down(start);
    await tester.pump();
    await gesture.moveTo(start + Offset(dayWidth, 0));
    await tester.pump();
    await gesture.cancel();
    await tester.pumpAndSettle();

    final scrollController = tester
        .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
        .controller!;
    scrollController.jumpTo(600);
    await tester.pump();
    final surface = find.byKey(const ValueKey('week-calendar-pinch-surface'));
    await tester.dragFrom(
      tester.getTopLeft(surface) + const Offset(24, 200),
      const Offset(0, -80),
    );
    await tester.pumpAndSettle();

    expect(scrollController.offset, greaterThan(600));
    expect(tester.takeException(), isNull);
  });

  for (final hourHeight in const [36.0, 52.0, 92.0]) {
    for (final durationMinutes in const [5, 10, 15, 30]) {
      testWidgets('$durationMinutes-minute draft has exact outline height at '
          '$hourHeight px/hour', (tester) async {
        final draft = WeekCalendarDraft(
          id: 'short-draft',
          startAt: DateTime(2026, 7, 8, 10),
          endAt: DateTime(
            2026,
            7,
            8,
            10,
          ).add(Duration(minutes: durationMinutes)),
          createdAt: DateTime(2026, 7, 8, 5, 30),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: WeekCalendarView(
                now: DateTime(2026, 7, 8, 7, 30),
                initialWeek: WeekRange(
                  start: CalendarDay(year: 2026, month: 7, day: 6),
                ),
                draft: draft,
                hourHeight: hourHeight,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final body = find.byKey(
          const ValueKey('week-calendar-draft-body-short-draft-2'),
        );
        final expectedHeight = durationMinutes * hourHeight / 60;

        expect(tester.getSize(body).height, closeTo(expectedHeight, 0.001));
        expect(
          tester.getSize(body).height / (hourHeight / 60),
          closeTo(draft.duration.inMinutes, 0.001),
        );
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final hourHeight in const [36.0, 52.0, 92.0]) {
    testWidgets(
      'overlapping handles resize to exact durations at $hourHeight px/hour',
      (tester) async {
        var draft = WeekCalendarDraft(
          id: 'overlapping-handles-draft',
          startAt: DateTime(2026, 7, 8, 10),
          endAt: DateTime(2026, 7, 8, 10, 5),
          createdAt: DateTime(2026, 7, 8, 5, 30),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 390,
                  child: StatefulBuilder(
                    builder: (context, setState) => WeekCalendarView(
                      now: DateTime(2026, 7, 8, 7, 30),
                      initialWeek: WeekRange(
                        start: CalendarDay(year: 2026, month: 7, day: 6),
                      ),
                      draft: draft,
                      hourHeight: hourHeight,
                      onDraftChanged: (value) => setState(() => draft = value),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final pixelsPerMinute = hourHeight / 60;
        final startHandle = find.byKey(
          const ValueKey('week-calendar-draft-start-handle'),
        );
        final endHandle = find.byKey(
          const ValueKey('week-calendar-draft-end-handle'),
        );
        expect(tester.getSize(startHandle).width, closeTo(48, 0.001));
        expect(tester.getSize(startHandle).height, closeTo(48, 0.001));
        expect(tester.getSize(endHandle).width, closeTo(48, 0.001));
        expect(tester.getSize(endHandle).height, closeTo(48, 0.001));
        expect(
          tester.getRect(startHandle).overlaps(tester.getRect(endHandle)),
          isTrue,
        );

        await _rawDrag(
          tester,
          startHandle,
          Offset(0, -5 * pixelsPerMinute),
          pointer: 41,
        );
        expect(draft.startAt, DateTime(2026, 7, 8, 9, 55));
        expect(draft.endAt, DateTime(2026, 7, 8, 10, 5));
        expect(draft.duration, const Duration(minutes: 10));

        await _rawDrag(
          tester,
          endHandle,
          Offset(0, 5 * pixelsPerMinute),
          pointer: 42,
        );
        expect(draft.startAt, DateTime(2026, 7, 8, 9, 55));
        expect(draft.endAt, DateTime(2026, 7, 8, 10, 10));
        expect(draft.duration, const Duration(minutes: 15));

        final body = find.byKey(
          const ValueKey(
            'week-calendar-draft-body-overlapping-handles-draft-2',
          ),
        );
        expect(
          tester.getSize(body).height,
          closeTo(draft.duration.inMinutes * pixelsPerMinute, 0.001),
        );

        final dayWidth =
            tester.getSize(find.byType(CustomPaint).last).width / 7;
        await _rawDragFrom(
          tester,
          tester.getRect(body).center,
          Offset(dayWidth, 0),
          pointer: 43,
        );
        expect(draft.startAt, DateTime(2026, 7, 9, 9, 55));
        expect(draft.endAt, DateTime(2026, 7, 9, 10, 10));
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final resizeStart in const [true, false]) {
    for (final edge in const [
      Alignment.topLeft,
      Alignment.topRight,
      Alignment.bottomLeft,
      Alignment.bottomRight,
    ]) {
      final handleName = resizeStart ? 'start' : 'end';
      testWidgets(
        '$handleName handle keeps its 48px boundary target at $edge',
        (tester) async {
          var draft = WeekCalendarDraft(
            id: 'boundary-handle-draft',
            startAt: resizeStart
                ? DateTime(2026, 7, 6)
                : DateTime(2026, 7, 12, 22, 55),
            endAt: resizeStart
                ? DateTime(2026, 7, 6, 1)
                : DateTime(2026, 7, 12, 23, 55),
            createdAt: DateTime(2026, 7, 5, 23),
          );
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 390,
                    child: StatefulBuilder(
                      builder: (context, setState) => WeekCalendarView(
                        now: resizeStart
                            ? DateTime(2026, 7, 6)
                            : DateTime(2026, 7, 12, 23, 55),
                        initialWeek: WeekRange(
                          start: CalendarDay(year: 2026, month: 7, day: 6),
                        ),
                        draft: draft,
                        hourHeight: 92,
                        onDraftChanged: (value) =>
                            setState(() => draft = value),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final handle = find.byKey(
            ValueKey(
              resizeStart
                  ? 'week-calendar-draft-start-handle'
                  : 'week-calendar-draft-end-handle',
            ),
          );
          final handleRect = tester.getRect(handle);
          final edgePoint = edge
              .withinRect(handleRect)
              .translate(edge.x < 0 ? 1 : -1, edge.y < 0 ? 1 : -1);
          final surfaceRect = tester.getRect(
            find.byKey(const ValueKey('week-calendar-pinch-surface')),
          );

          expect(tester.getSize(handle).width, closeTo(48, 0.001));
          expect(tester.getSize(handle).height, closeTo(48, 0.001));
          expect(surfaceRect.contains(edgePoint), isTrue);
          await _rawDragFrom(
            tester,
            edgePoint,
            const Offset(0, 8),
            pointer: resizeStart ? 44 : 45,
          );
          expect(
            draft.startAt,
            resizeStart
                ? DateTime(2026, 7, 6, 0, 5)
                : DateTime(2026, 7, 12, 22, 55),
          );
          expect(
            draft.endAt,
            resizeStart ? DateTime(2026, 7, 6, 1) : DateTime(2026, 7, 13),
          );
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets('transparent draft target margins pass grid taps through', (
    tester,
  ) async {
    WeekCalendarTapTarget? tappedTarget;
    final draft = WeekCalendarDraft(
      id: 'transparent-margin-draft',
      startAt: DateTime(2026, 7, 8, 10),
      endAt: DateTime(2026, 7, 8, 11),
      createdAt: DateTime(2026, 7, 8, 5, 30),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WeekCalendarView(
            now: DateTime(2026, 7, 8, 7, 30),
            initialWeek: WeekRange(
              start: CalendarDay(year: 2026, month: 7, day: 6),
            ),
            draft: draft,
            hourHeight: 92,
            onTargetTap: (target, week) => tappedTarget = target,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final bodyRect = tester.getRect(
      find.byKey(
        const ValueKey('week-calendar-draft-body-transparent-margin-draft-2'),
      ),
    );
    final startRect = tester.getRect(
      find.byKey(const ValueKey('week-calendar-draft-start-handle')),
    );
    final endRect = tester.getRect(
      find.byKey(const ValueKey('week-calendar-draft-end-handle')),
    );
    final transparentPoint = Offset(bodyRect.center.dx, bodyRect.top - 12);
    expect(bodyRect.contains(transparentPoint), isFalse);
    expect(startRect.contains(transparentPoint), isFalse);
    expect(endRect.contains(transparentPoint), isFalse);

    await tester.tapAt(transparentPoint);
    await tester.pump();

    expect(tappedTarget, isNotNull);
    expect(tappedTarget!.day, CalendarDay(year: 2026, month: 7, day: 8));
    // hourHeight 92 falls in the 30-minute snap bracket. Taps floor (not
    // round) to their bracket's start, so a tap ~8 minutes before 10:00
    // lands at 9:30, not 10:00 — see the comment on
    // `weekCalendarTapTargetFromPosition`.
    expect(tappedTarget!.time.minutesSinceMidnight, 9 * 60 + 30);
    expect(tester.takeException(), isNull);
  });

  for (final hourHeight in const [52.0, 36.0]) {
    testWidgets(
      'raw pointers move body and resize both handles at $hourHeight px/hour',
      (tester) async {
        var draft = WeekCalendarDraft(
          id: 'draft-1',
          startAt: DateTime(2026, 7, 8, 10),
          endAt: DateTime(2026, 7, 8, 11),
          createdAt: DateTime(2026, 7, 8, 5, 30),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) => WeekCalendarView(
                  now: DateTime(2026, 7, 8, 7, 30),
                  initialWeek: WeekRange(
                    start: CalendarDay(year: 2026, month: 7, day: 6),
                  ),
                  draft: draft,
                  hourHeight: hourHeight,
                  onDraftChanged: (value) => setState(() => draft = value),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await _rawDrag(
          tester,
          find.byKey(const ValueKey('week-calendar-draft-start-handle')),
          const Offset(0, 1000),
          pointer: 51,
        );
        expect(draft.duration, weekCalendarDraftMinimumDuration);

        final body = find.byKey(
          const ValueKey('week-calendar-draft-body-draft-1-2'),
        );
        final bodyRect = tester.getRect(body);
        final dayWidth =
            tester.getSize(find.byType(CustomPaint).last).width / 7;
        await _rawDragFrom(
          tester,
          bodyRect.center,
          Offset(dayWidth, 0),
          pointer: 52,
        );
        expect(draft.startAt, DateTime(2026, 7, 9, 10, 55));
        expect(draft.endAt, DateTime(2026, 7, 9, 11));
        expect(draft.duration, weekCalendarDraftMinimumDuration);

        await _rawDrag(
          tester,
          find.byKey(const ValueKey('week-calendar-draft-start-handle')),
          const Offset(0, -30),
          pointer: 53,
        );
        expect(draft.startAt.isBefore(DateTime(2026, 7, 9, 10, 55)), isTrue);
        expect(draft.duration, greaterThan(weekCalendarDraftMinimumDuration));
        expect(draft.startAt.minute % 5, 0);
        final afterStartResize = draft.duration;

        await _rawDrag(
          tester,
          find.byKey(const ValueKey('week-calendar-draft-end-handle')),
          const Offset(0, 30),
          pointer: 54,
        );
        expect(draft.duration, greaterThan(afterStartResize));
        expect(draft.endAt.minute % 5, 0);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final visibleDays in const [3, DateTime.daysPerWeek]) {
    testWidgets(
      'body drag moves the draft by whole days at $visibleDays-day width',
      (tester) async {
        final startDay = CalendarDay(year: 2026, month: 7, day: 6);
        var draft = WeekCalendarDraft(
          id: 'edge-draft',
          startAt: DateTime(2026, 7, 6, 10),
          endAt: DateTime(2026, 7, 6, 11),
          createdAt: DateTime(2026, 7, 6, 5),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  return WeekCalendarView(
                    now: DateTime(2026, 7, 6, 7),
                    visibleDays: visibleDays,
                    initialWeek: WeekRange(
                      start: startDay,
                      visibleDays: visibleDays,
                    ),
                    draft: draft,
                    onDraftChanged: (value) => setState(() => draft = value),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // A move is committed on release with no week-boundary clamp (see the
        // comment on `_DraftBlockState._applyDragDelta`): the day/minute delta
        // is derived purely from the raw drag distance divided by one day's
        // pixel width, so dragging by exactly one day's width moves the draft
        // by exactly one day regardless of how close that lands to either
        // edge of the visible window. Its rendered day index within the
        // window (the numeric suffix on its key) is architecture-specific —
        // the 3-day view pages one whole day at a time, so the segment is
        // always index 0 on its own page, while the 7-day view lays every day
        // out side by side, so the index tracks how far the day has moved —
        // so look the body up by key prefix instead of a specific index.
        bool isDraftBody(Widget widget) =>
            widget.key is ValueKey<String> &&
            (widget.key as ValueKey<String>).value.startsWith(
              'week-calendar-draft-body-edge-draft-',
            );
        var body = find.byWidgetPredicate(isDraftBody);
        var rect = tester.getRect(body);
        // `_DraftBlockState` renders the body 4px narrower than the day
        // column it occupies.
        final dayWidth = rect.width + 4;
        await _rawDragFrom(
          tester,
          Offset(rect.left + 6, rect.center.dy),
          Offset(dayWidth, 0),
          pointer: 61,
        );
        expect(draft.startAt, DateTime(2026, 7, 7, 10));
        expect(draft.endAt, DateTime(2026, 7, 7, 11));
        body = find.byWidgetPredicate(isDraftBody);
        expect(body, findsOneWidget);

        rect = tester.getRect(body);
        await _rawDragFrom(
          tester,
          Offset(rect.left + 6, rect.center.dy),
          Offset(-dayWidth, 0),
          pointer: 62,
        );
        expect(draft.startAt, DateTime(2026, 7, 6, 10));
        expect(draft.endAt, DateTime(2026, 7, 6, 11));
        body = find.byWidgetPredicate(isDraftBody);
        expect(body, findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final visibleDays in const [3, DateTime.daysPerWeek]) {
    testWidgets('a draft can be paged away from and re-placed by tapping at '
        '$visibleDays-day width', (tester) async {
      final taps = <WeekCalendarTapTarget>[];
      final draft = WeekCalendarDraft(
        id: 'paged-draft',
        startAt: DateTime(2026, 7, 6, 9),
        endAt: DateTime(2026, 7, 6, 11),
        createdAt: DateTime(2026, 7, 6, 5),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WeekCalendarView(
              now: DateTime(2026, 7, 6, 7),
              visibleDays: visibleDays,
              initialWeek: WeekRange(
                start: CalendarDay(year: 2026, month: 7, day: 6),
                visibleDays: visibleDays,
              ),
              draft: draft,
              onDraftChanged: (_) {},
              onTargetTap: (target, _) => taps.add(target),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final pageView = find.byType(PageView);
      final pages = tester.widget<PageView>(pageView).controller!;
      final initialPage = pages.page!;
      final body = find.byKey(
        const ValueKey('week-calendar-draft-body-paged-draft-0'),
      );

      // Touching the draft itself neither re-places it nor pages.
      await tester.tapAt(tester.getCenter(body));
      await tester.pumpAndSettle();
      expect(taps, isEmpty);
      final drag = await tester.startGesture(tester.getCenter(body));
      await tester.pump();
      expect(
        tester.widget<PageView>(pageView).physics,
        isA<NeverScrollableScrollPhysics>(),
      );
      for (var i = 0; i < 5; i++) {
        await drag.moveBy(const Offset(-40, 0));
        await tester.pump();
      }
      expect(pages.page, initialPage);
      await drag.up();
      await tester.pumpAndSettle();
      expect(tester.widget<PageView>(pageView).physics, isNull);

      // Swiping the grid pages; tapping there reports the new day.
      final viewRect = tester.getRect(find.byType(WeekCalendarView));
      await tester.flingFrom(
        Offset(viewRect.right - 40, viewRect.center.dy),
        const Offset(-250, 0),
        1200,
      );
      await tester.pumpAndSettle();
      expect(pages.page, greaterThan(initialPage));
      await tester.tapAt(Offset(viewRect.right - 20, viewRect.center.dy));
      await tester.pumpAndSettle();
      expect(taps, hasLength(1));
      expect(
        taps.single.day.compareTo(
          CalendarDay(year: 2026, month: 7, day: 6).addDays(visibleDays - 1),
        ),
        greaterThan(0),
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a draft leaves both paging and pinch zoom available', (
    tester,
  ) async {
    var hourHeight = 52.0;
    final draft = WeekCalendarDraft(
      id: 'draft-1',
      startAt: DateTime(2026, 7, 8, 10),
      endAt: DateTime(2026, 7, 8, 11),
      createdAt: DateTime(2026, 7, 8, 5, 30),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => WeekCalendarView(
              now: DateTime(2026, 7, 8, 7, 30),
              draft: draft,
              hourHeight: hourHeight,
              onHourHeightChanged: (value) {
                setState(() => hourHeight = value);
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.widget<PageView>(find.byType(PageView)).physics, isNull);
    final surface = find.byKey(const ValueKey('week-calendar-pinch-surface'));
    final center = tester.getCenter(surface);
    final first = await tester.createGesture(pointer: 31);
    final second = await tester.createGesture(pointer: 32);
    await first.down(center - const Offset(0, 40));
    await second.down(center + const Offset(0, 40));
    await first.moveTo(center - const Offset(0, 120));
    await second.moveTo(center + const Offset(0, 120));
    await tester.pump();
    await first.up();
    await second.up();
    await tester.pumpAndSettle();

    expect(hourHeight, greaterThan(52));
    expect(
      find.byKey(const ValueKey('week-calendar-draft-start-handle')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'draft manipulation owns scroll and pinch interrupts it without loss',
    (tester) async {
      var hourHeight = 52.0;
      var draft = WeekCalendarDraft(
        id: 'draft-1',
        startAt: DateTime(2026, 7, 8, 10),
        endAt: DateTime(2026, 7, 8, 12),
        createdAt: DateTime(2026, 7, 8, 5, 30),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => WeekCalendarView(
                now: DateTime(2026, 7, 8, 7, 30),
                initialWeek: WeekRange(
                  start: CalendarDay(year: 2026, month: 7, day: 6),
                ),
                draft: draft,
                hourHeight: hourHeight,
                onDraftChanged: (value) => setState(() => draft = value),
                onHourHeightChanged: (value) {
                  setState(() => hourHeight = value);
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final scrollController = tester
          .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
          .controller!;
      final initialScroll = scrollController.offset;
      final body = find.byKey(
        const ValueKey('week-calendar-draft-body-draft-1-2'),
      );
      final center = tester.getCenter(body);
      final first = await tester.createGesture(pointer: 41);
      await first.down(center);
      await tester.pump();
      await first.moveTo(center + const Offset(0, -20));
      await tester.pump();
      await first.moveTo(center + const Offset(0, -40));
      await tester.pump();
      expect(scrollController.offset, initialScroll);
      // A move is only previewed (via the drag overlay ghost) until the
      // pointer is released — see the comment on
      // `_DraftBlockState._applyDragDelta` — so `draft` itself hasn't
      // changed yet even though the gesture is already underway.
      expect(draft.startAt, DateTime(2026, 7, 8, 10));
      expect(draft.duration, const Duration(hours: 2));

      final second = await tester.createGesture(pointer: 42);
      await second.down(center + const Offset(0, 80));
      await tester.pump();
      expect(draft.startAt, DateTime(2026, 7, 8, 10));
      await first.moveTo(center + const Offset(0, -120));
      await second.moveTo(center + const Offset(0, 180));
      await tester.pump();
      // The second pointer's arrival hands the gesture to the page-level
      // pinch recognizer, which zooms independently of the still-previewed
      // (uncommitted) draft move — and cancels that move preview outright,
      // since `interactionEnabled` on the draft block flips off as soon as
      // pinching starts (see `_DraftBlockState.didUpdateWidget`).
      expect(draft.startAt, DateTime(2026, 7, 8, 10));
      expect(hourHeight, greaterThan(52));

      await first.up();
      await second.up();
      await tester.pumpAndSettle();
      // The move preview was cancelled (not committed) once the gesture
      // handed off to pinch, so the draft's start/end are unchanged even
      // though the first pointer kept moving afterward.
      expect(draft.startAt, DateTime(2026, 7, 8, 10));
      expect(draft.duration, const Duration(hours: 2));
      final surface = find.byKey(const ValueKey('week-calendar-pinch-surface'));
      final surfaceTopLeft = tester.getTopLeft(surface);
      await tester.dragFrom(
        surfaceTopLeft + const Offset(24, 120),
        const Offset(0, -80),
      );
      await tester.pumpAndSettle();
      expect(scrollController.offset, greaterThan(initialScroll));
      expect(
        find.byKey(const ValueKey('week-calendar-draft-start-handle')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('keeps three compact overlapping blocks inside their day lanes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WeekCalendarView(
            now: DateTime(2026, 7, 8, 7, 30),
            initialWeek: WeekRange(
              start: CalendarDay(year: 2026, month: 7, day: 6),
            ),
            wakePlans: [
              buildPlan(
                id: 'plan-1',
                targetDay: CalendarDay(year: 2026, month: 7, day: 8),
                targetTime: TimeOfDayMinutes.fromHourMinute(hour: 7, minute: 0),
              ),
              buildPlan(
                id: 'plan-2',
                targetDay: CalendarDay(year: 2026, month: 7, day: 8),
                targetTime: TimeOfDayMinutes.fromHourMinute(hour: 7, minute: 0),
              ),
              buildPlan(
                id: 'plan-3',
                targetDay: CalendarDay(year: 2026, month: 7, day: 8),
                targetTime: TimeOfDayMinutes.fromHourMinute(hour: 7, minute: 0),
              ),
            ],
          ),
        ),
      ),
    );

    const timeAxisWidth = 52;
    const dayWidth = (390 - timeAxisWidth) / DateTime.daysPerWeek;
    final blockFinder = find.byWidgetPredicate((widget) {
      final key = widget.key;
      return widget is Material &&
          key is ValueKey<String> &&
          key.value.startsWith('week-calendar-wake-plan-block-');
    });

    expect(blockFinder, findsNWidgets(3));

    final blockRects = [
      for (var index = 0; index < 3; index++)
        tester.getRect(blockFinder.at(index)),
    ]..sort((left, right) => left.left.compareTo(right.left));

    expect(blockRects[0].right, lessThanOrEqualTo(blockRects[1].left));
    expect(blockRects[1].right, lessThanOrEqualTo(blockRects[2].left));
    expect(
      blockRects.last.right - blockRects.first.left,
      lessThanOrEqualTo(dayWidth),
    );
  });

  testWidgets(
    'three-day mode pages, renders blocks, and maps taps by one day',
    (tester) async {
      WeekCalendarTapTarget? selected;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WeekCalendarView(
              now: DateTime(2026, 7, 6, 7, 30),
              visibleDays: 3,
              initialWeek: WeekRange(
                start: CalendarDay(year: 2026, month: 7, day: 6),
                visibleDays: 3,
              ),
              wakePlans: [
                buildPlan(
                  id: 'three-day-plan',
                  targetDay: CalendarDay(year: 2026, month: 7, day: 8),
                  targetTime: TimeOfDayMinutes.fromHourMinute(
                    hour: 7,
                    minute: 0,
                  ),
                ),
              ],
              onTargetTap: (target, week) => selected = target,
            ),
          ),
        ),
      );

      expect(find.text('Mon'), findsOneWidget);
      expect(find.text('Tue'), findsOneWidget);
      expect(find.text('Wed'), findsOneWidget);
      // `_ScrollSyncedDateHeader` renders two extra buffer days past the
      // visible window's right edge for smooth-scroll continuity (Thu, Fri
      // here), so "Sat" — three days past Wed — is the first weekday
      // that's genuinely absent.
      expect(find.text('Sat'), findsNothing);
      expect(find.textContaining('13 alarms'), findsOneWidget);

      // The 3-day width routes through `_ContinuousDayPager`, which pages
      // by single whole-width days rather than laying multiple days out
      // side by side in one grid — so the first built page's tap surface
      // covers only its own day (Mon here) regardless of the tapped
      // horizontal fraction.
      final tapSurface = find
          .byWidgetPredicate(
            (widget) => widget is GestureDetector && widget.onTapUp != null,
          )
          .first;
      final size = tester.getSize(tapSurface);
      tester.widget<GestureDetector>(tapSurface).onTapUp!(
        TapUpDetails(
          localPosition: Offset(size.width * 5 / 6, size.height * 10 / 24),
          kind: PointerDeviceKind.touch,
        ),
      );
      await tester.pump();
      expect(selected?.day, CalendarDay(year: 2026, month: 7, day: 6));

      await tester.drag(find.byType(PageView), const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(find.text('Mon'), findsNothing);
      expect(find.text('Tue'), findsNothing);
      expect(find.text('Wed'), findsOneWidget);
      expect(find.text('Thu'), findsOneWidget);
      expect(find.text('Fri'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'two-finger diagonal pinch zooms without paging then restores page swipe',
    (tester) async {
      var hourHeight = 52.0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                return WeekCalendarView(
                  now: DateTime(2026, 7, 6, 7, 30),
                  visibleDays: 3,
                  initialWeek: WeekRange(
                    start: CalendarDay(year: 2026, month: 7, day: 6),
                    visibleDays: 3,
                  ),
                  hourHeight: hourHeight,
                  onHourHeightChanged: (value) {
                    setState(() {
                      hourHeight = value;
                    });
                  },
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final surface = find.byKey(const ValueKey('week-calendar-pinch-surface'));
      final center = tester.getCenter(surface);
      final first = await tester.createGesture(pointer: 11);
      final second = await tester.createGesture(pointer: 12);
      await first.down(center + const Offset(-40, -10));
      await second.down(center + const Offset(40, 10));
      await tester.pump();

      expect(
        tester.widget<PageView>(find.byType(PageView)).physics,
        isA<NeverScrollableScrollPhysics>(),
      );

      // Sized to land close to the old fixed zoom bound (92px/hour) rather
      // than the current, much higher, max, so the hour labels this test
      // checks for stay at the same scroll position as originally tuned.
      await first.moveTo(center + const Offset(-67.7, -27.1));
      await second.moveTo(center + const Offset(67.7, 27.1));
      await tester.pumpAndSettle();

      expect(hourHeight, greaterThan(52));
      expect(find.text('6'), findsOneWidget);
      expect(find.text('8'), findsOneWidget);
      // `_ScrollSyncedDateHeader` renders two extra buffer days past the
      // visible window's right edge for smooth-scroll continuity (9, 10
      // here), so 11 — three days past 8 — is the first day-of-month label
      // that's genuinely absent.
      expect(find.text('11'), findsNothing);

      await first.up();
      await second.up();
      await tester.pumpAndSettle();
      // Paging is re-enabled the instant the pinch's physics lock lifts.
      expect(
        tester.widget<PageView>(find.byType(PageView)).physics,
        isNot(isA<NeverScrollableScrollPhysics>()),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a second touch within pan slop wins the arena at both zoom bounds',
    (tester) async {
      var hourHeight = 52.0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => WeekCalendarView(
                now: DateTime(2026, 7, 6, 7, 30),
                hourHeight: hourHeight,
                onHourHeightChanged: (value) {
                  setState(() => hourHeight = value);
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final surface = find.byKey(const ValueKey('week-calendar-pinch-surface'));
      final center = tester.getCenter(surface);
      final focalY = tester.getSize(surface).height / 2;
      final firstPinchFocalY = focalY + 3;
      final scrollController = tester
          .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
          .controller!;
      final focalMinuteBefore =
          (scrollController.offset + firstPinchFocalY) / (hourHeight / 60);

      final first = await tester.createGesture(pointer: 71);
      final second = await tester.createGesture(pointer: 72);
      await first.down(center - const Offset(40, 0));
      await first.moveTo(center - const Offset(45, -6));
      await tester.pump();
      await second.down(center + const Offset(40, 0));
      await first.moveTo(center - const Offset(520, 0));
      await second.moveTo(center + const Offset(520, 0));
      await tester.pumpAndSettle();

      expect(hourHeight, weekCalendarMaxHourHeight);
      final focalMinuteAtMaximum =
          (scrollController.offset + focalY) / (hourHeight / 60);
      expect(focalMinuteAtMaximum, closeTo(focalMinuteBefore, 0.01));

      await first.moveTo(center + const Offset(-220, 40));
      await second.moveTo(center + const Offset(220, 40));
      final focalMinuteAfterBoundedTranslation =
          (scrollController.offset + focalY + 40) / (hourHeight / 60);
      expect(
        focalMinuteAfterBoundedTranslation,
        closeTo(focalMinuteBefore, 0.01),
      );
      await first.up();
      await second.up();
      await tester.pumpAndSettle();

      final focalMinuteBeforeMinimum =
          (scrollController.offset + focalY) / (hourHeight / 60);

      final third = await tester.createGesture(pointer: 73);
      final fourth = await tester.createGesture(pointer: 74);
      await third.down(center - const Offset(120, 0));
      await tester.pump(const Duration(milliseconds: 50));
      await fourth.down(center + const Offset(120, 0));
      // This pinch starts from the post-max hourHeight left by the previous
      // gesture (weekCalendarMaxHourHeight), so the pinch-in ratio needs to
      // be small enough that even scaled from that much higher starting
      // point, the result still lands below the minimum and clamps to it.
      await third.moveTo(center - const Offset(2, 0));
      await fourth.moveTo(center + const Offset(2, 0));
      await tester.pumpAndSettle();

      expect(hourHeight, weekCalendarMinHourHeight);
      final focalMinuteAtMinimum =
          (scrollController.offset + focalY) / (hourHeight / 60);
      expect(focalMinuteAtMinimum, closeTo(focalMinuteBeforeMinimum, 0.01));
      await third.up();
      await fourth.up();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('pinch around 23:00 preserves the focal minute', (tester) async {
    var hourHeight = 52.0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => WeekCalendarView(
              now: DateTime(2026, 7, 6, 23),
              hourHeight: hourHeight,
              onHourHeightChanged: (value) {
                setState(() => hourHeight = value);
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final surface = find.byKey(const ValueKey('week-calendar-pinch-surface'));
    final scrollController = tester
        .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
        .controller!;
    const targetMinute = 23 * 60.0;
    final focalY = (targetMinute * (hourHeight / 60)) - scrollController.offset;
    expect(focalY, inInclusiveRange(0, tester.getSize(surface).height));
    final focalPoint =
        tester.getTopLeft(surface) +
        Offset(tester.getSize(surface).width / 2, focalY);

    final first = await tester.createGesture(pointer: 75);
    final second = await tester.createGesture(pointer: 76);
    await first.down(focalPoint - const Offset(40, 0));
    await second.down(focalPoint + const Offset(40, 0));
    await first.moveTo(focalPoint - const Offset(480, 0));
    await second.moveTo(focalPoint + const Offset(480, 0));
    await tester.pumpAndSettle();

    expect(hourHeight, weekCalendarMaxHourHeight);
    final focalMinuteAfter =
        (scrollController.offset + focalY) / (hourHeight / 60);
    expect(focalMinuteAfter, closeTo(targetMinute, 0.01));
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('pinch keeps its focal point across multiple pumped moves', (
    tester,
  ) async {
    var hourHeight = 52.0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              return WeekCalendarView(
                now: DateTime(2026, 7, 6, 7, 30),
                hourHeight: hourHeight,
                onHourHeightChanged: (value) {
                  setState(() {
                    hourHeight = value;
                  });
                },
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final surface = find.byKey(const ValueKey('week-calendar-pinch-surface'));
    final center = tester.getCenter(surface);
    final focalY = tester.getSize(surface).height / 2;
    final scrollController = tester
        .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
        .controller!;
    final focalMinuteBefore =
        (scrollController.offset + focalY) / (hourHeight / 60);
    final first = await tester.createGesture(pointer: 31);
    final second = await tester.createGesture(pointer: 32);
    await first.down(center + const Offset(-40, 0));
    await second.down(center + const Offset(40, 0));
    await tester.pump();

    await first.moveTo(center + const Offset(-80, 0));
    await tester.pump();
    expect(tester.takeException(), isNull);
    final heightAfterFirstMove = hourHeight;

    await second.moveTo(center + const Offset(400, 60));
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(hourHeight, greaterThan(heightAfterFirstMove));
    expect(hourHeight, weekCalendarMaxHourHeight);
    await first.moveTo(center + const Offset(-80, 40));
    await second.moveTo(center + const Offset(400, 100));
    await tester.pump();
    final focalMinuteAfter =
        (scrollController.offset + focalY + 70) / (hourHeight / 60);
    expect(focalMinuteAfter, closeTo(focalMinuteBefore, 0.01));

    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'cancelled pinch clears focal state before an external height update',
    (tester) async {
      var hourHeight = 52.0;
      late StateSetter updateHarness;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                updateHarness = setState;
                return WeekCalendarView(
                  now: DateTime(2026, 7, 8, 7, 30),
                  hourHeight: hourHeight,
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final scrollController = tester
          .widget<SingleChildScrollView>(find.byType(SingleChildScrollView))
          .controller!;
      final initialScrollOffset = scrollController.offset;
      final surface = find.byKey(const ValueKey('week-calendar-pinch-surface'));
      final center = tester.getCenter(surface);
      final first = await tester.createGesture(pointer: 21);
      final second = await tester.createGesture(pointer: 22);
      await first.down(center + const Offset(-40, 0));
      await second.down(center + const Offset(40, 0));
      await tester.pump();
      await first.cancel();
      await second.cancel();
      await tester.pumpAndSettle();

      expect(
        tester.widget<PageView>(find.byType(PageView)).physics,
        isNot(isA<NeverScrollableScrollPhysics>()),
      );
      await tester.dragFrom(
        tester.getTopLeft(surface) + const Offset(24, 120),
        const Offset(0, -80),
      );
      await tester.pumpAndSettle();
      expect(scrollController.offset, greaterThan(initialScrollOffset));
      final beforeTopMinute = scrollController.offset / (hourHeight / 60);

      updateHarness(() {
        hourHeight = 92;
      });
      await tester.pumpAndSettle();

      final afterTopMinute = scrollController.offset / (hourHeight / 60);
      expect(afterTopMinute, closeTo(beforeTopMinute, 0.01));

      await tester.drag(find.byType(PageView), const Offset(-600, 0));
      await tester.pumpAndSettle();
      expect(find.text('12'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

WakePlan buildPlan({
  required String id,
  required CalendarDay targetDay,
  required TimeOfDayMinutes targetTime,
  Duration startOffset = const Duration(minutes: 60),
  Duration interval = const Duration(minutes: 5),
}) {
  final now = DateTime(2026, 7, 1, 12);

  return WakePlan(
    id: id,
    title: id,
    targetTime: targetTime,
    startOffset: startOffset,
    interval: interval,
    repeatRule: RepeatRule.oneTime(targetDay),
    isEnabled: true,
    status: WakePlanStatus.scheduled,
    soundId: 'default',
    vibrationEnabled: true,
    createdAt: now,
    updatedAt: now,
  );
}

Future<void> _rawDrag(
  WidgetTester tester,
  Finder finder,
  Offset offset, {
  required int pointer,
}) {
  return _rawDragFrom(
    tester,
    tester.getCenter(finder),
    offset,
    pointer: pointer,
  );
}

Future<void> _rawDragFrom(
  WidgetTester tester,
  Offset start,
  Offset offset, {
  required int pointer,
}) async {
  final gesture = await tester.createGesture(pointer: pointer);
  await gesture.down(start);
  await tester.pump();
  await gesture.moveTo(start + (offset / 2));
  await tester.pump();
  await gesture.moveTo(start + offset);
  await tester.pump();
  await gesture.up();
  await tester.pumpAndSettle();
}
