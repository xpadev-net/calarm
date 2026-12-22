import 'package:calarm/core/time/time.dart';
import 'package:calarm/features/wake_plan/domain/wake_plan_domain.dart';
import 'package:calarm/features/week_calendar/presentation/week_calendar_grid_widgets.dart';
import 'package:calarm/features/week_calendar/presentation/week_calendar_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('1-day scroll moves blocks without rebuilding them', (
    tester,
  ) async {
    await _pumpCalendar(tester, visibleDays: 1);
    final block = find.byType(WeekCalendarWakePlanBlockView).first;
    final before = tester.widget(block);
    final topBefore = tester.getTopLeft(block).dy;

    final position = tester
        .state<ScrollableState>(find.byType(Scrollable).first)
        .position;
    position.jumpTo(position.pixels + 20);
    await tester.pump();

    expect(tester.widget(block), same(before));
    expect(tester.getTopLeft(block).dy, closeTo(topBefore - 20, 0.01));

    // Crossing into later days has to refresh the window's content.
    position.jumpTo(position.pixels + 3 * 24 * 56);
    await tester.pump();
    expect(find.byType(WeekCalendarWakePlanBlockView), findsWidgets);
    expect(tester.widget(block), isNot(same(before)));
  });

  testWidgets('3-day swipe moves header cells without rebuilding them', (
    tester,
  ) async {
    await _pumpCalendar(tester, visibleDays: 3);
    final cell = find.ancestor(
      of: find.text('Tue'),
      matching: find.byType(WeekCalendarDateHeaderCell),
    );
    final before = tester.widget(cell);
    final leftBefore = tester.getTopLeft(cell).dx;

    final position = tester
        .widget<PageView>(find.byType(PageView))
        .controller!
        .position;
    position.jumpTo(position.pixels + 20);
    await tester.pump();
    final middle = tester.widget(cell);
    expect(tester.getTopLeft(cell).dx, closeTo(leftBefore - 20, 0.01));
    position.jumpTo(position.pixels + 20);
    await tester.pump();

    expect(tester.widget(cell), same(middle));
    expect(middle, same(before));
    expect(tester.getTopLeft(cell).dx, closeTo(leftBefore - 40, 0.01));
  });
}

Future<void> _pumpCalendar(WidgetTester tester, {required int visibleDays}) {
  final createdAt = DateTime(2026, 7, 1);
  final plan = WakePlan(
    id: 'daily',
    title: 'Daily',
    targetTime: TimeOfDayMinutes.fromHourMinute(hour: 8, minute: 0),
    startOffset: const Duration(minutes: 60),
    interval: const Duration(minutes: 5),
    repeatRule: RepeatRule.weekly(Weekday.values.toSet()),
    isEnabled: true,
    status: WakePlanStatus.scheduled,
    soundId: 'default',
    vibrationEnabled: true,
    createdAt: createdAt,
    updatedAt: createdAt,
  );
  return tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: WeekCalendarView(
          // A Monday.
          now: DateTime(2026, 7, 6, 7),
          visibleDays: visibleDays,
          wakePlans: [plan],
        ),
      ),
    ),
  );
}
