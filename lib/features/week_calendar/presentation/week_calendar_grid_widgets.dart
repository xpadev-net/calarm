import 'package:flutter/material.dart';

import '../../../core/time/time.dart';
import '../model/week_calendar_interaction.dart';
import 'week_calendar_format.dart';
import 'week_calendar_view.dart';

class WeekCalendarWakePlanBlockView extends StatelessWidget {
  const WeekCalendarWakePlanBlockView({
    super.key,
    required this.block,
    required this.pixelsPerMinute,
    required this.dayWidth,
    required this.onTap,
  });

  static const double _gap = 2;

  final WeekCalendarWakePlanBlock block;
  final double pixelsPerMinute;
  final double dayWidth;
  final WeekCalendarWakePlanTapCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final laneWidth = dayWidth / block.laneCount;
    final left = (block.dayIndex * dayWidth) + (block.laneIndex * laneWidth);
    final top = block.topMinute * pixelsPerMinute;
    final height = block.durationMinutes * pixelsPerMinute;
    final horizontalGap = laneWidth > (_gap * 2) ? _gap : laneWidth / 8;
    final blockWidth = (laneWidth - (horizontalGap * 2))
        .clamp(0, laneWidth)
        .toDouble();

    return Positioned(
      left: left + horizontalGap,
      top: top + _gap,
      width: blockWidth,
      height: (height - (_gap * 2)).clamp(18, double.infinity),
      child: _WakePlanBlockCard(block: block, onTap: onTap),
    );
  }
}

class _WakePlanBlockCard extends StatelessWidget {
  const _WakePlanBlockCard({required this.block, required this.onTap});

  final WeekCalendarWakePlanBlock block;
  final WeekCalendarWakePlanTapCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final labelColor = colorScheme.onPrimaryContainer;
    final label = weekCalendarWakePlanBlockLabel(block);
    // The label's first line is the wake target time.
    final targetTimeEnd = label.indexOf('\n');

    return Semantics(
      button: true,
      label: label,
      child: Material(
        key: ValueKey(
          'week-calendar-wake-plan-block-'
          '${block.wakePlan.id}-${block.day}-${block.laneIndex}',
        ),
        color: colorScheme.primaryContainer,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => onTap?.call(block.tapTarget),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Padding(
                // Clears the edge line while leaving short blocks some room.
                padding: block.containsTarget
                    ? const EdgeInsets.fromLTRB(6, 4, 6, 8)
                    : const EdgeInsets.fromLTRB(6, 8, 6, 4),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 120),
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: label.substring(0, targetTimeEnd),
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          TextSpan(text: label.substring(targetTimeEnd)),
                        ],
                      ),
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.labelSmall?.copyWith(
                        color: labelColor,
                        height: 1.12,
                      ),
                    ),
                  ),
                ),
              ),
              CustomPaint(
                painter: _BlockEdgePainter(
                  color: labelColor,
                  containsTarget: block.containsTarget,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Marks the wake target with a knobbed line along the bottom edge. Segments
/// that continue into the next day get a plain line along the top instead.
class _BlockEdgePainter extends CustomPainter {
  const _BlockEdgePainter({required this.color, required this.containsTarget});

  final Color color;
  final bool containsTarget;

  static const _inset = 6.0;
  static const _knobRadius = 3.0;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= _inset * 2) {
      return;
    }
    final y = containsTarget ? size.height - 5 : 4.0;
    final end = Offset(size.width - _inset, y);
    canvas.drawLine(
      Offset(_inset, y),
      end,
      Paint()
        ..color = containsTarget ? color : color.withValues(alpha: 0.4)
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round,
    );
    if (containsTarget) {
      canvas.drawCircle(end, _knobRadius, Paint()..color = color);
    }
  }

  @override
  bool shouldRepaint(_BlockEdgePainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.containsTarget != containsTarget;
  }
}

class WeekCalendarDateHeader extends StatelessWidget {
  const WeekCalendarDateHeader({
    super.key,
    required this.week,
    required this.now,
    this.holidays = const {},
  });

  final WeekRange week;
  final DateTime now;
  final Set<CalendarDay> holidays;

  @override
  Widget build(BuildContext context) {
    final today = CalendarDay.fromDateTime(now);

    return Row(
      children: [
        for (final day in week.days)
          Expanded(
            child: WeekCalendarDateHeaderCell(
              weekdayLabel: weekCalendarWeekdayLabel(day.weekday),
              dayLabel: '${day.day}',
              highlighted: day == today,
              dayKind: weekCalendarDateHeaderDayKind(day, holidays),
            ),
          ),
      ],
    );
  }
}

/// Reserves exactly the height a real [WeekCalendarDateHeader] cell takes, without
/// rendering any real weekday/day-number text, so it can size the fixed time
/// axis's header spacer without also being matched by `find.text('Mon')`
/// (etc.) finders in tests.
class WeekCalendarDateHeaderSizingProbe extends StatelessWidget {
  const WeekCalendarDateHeaderSizingProbe({super.key});

  @override
  Widget build(BuildContext context) {
    return const WeekCalendarDateHeaderCell(
      weekdayLabel: '',
      dayLabel: '',
      highlighted: false,
    );
  }
}

class WeekCalendarDateHeaderCell extends StatelessWidget {
  const WeekCalendarDateHeaderCell({
    super.key,
    required this.weekdayLabel,
    required this.dayLabel,
    required this.highlighted,
    this.dayKind = WeekCalendarDateHeaderDayKind.normal,
  });

  final String weekdayLabel;
  final String dayLabel;
  final bool highlighted;
  final WeekCalendarDateHeaderDayKind dayKind;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final dayKindColor = weekCalendarDateHeaderDayKindColor(
      dayKind,
      colorScheme.brightness,
    );

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              weekdayLabel,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                color: dayKindColor ?? colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: 2),
          Container(
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              color: highlighted ? colorScheme.primary : Colors.transparent,
            ),
            child: Text(
              dayLabel,
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: highlighted
                    ? colorScheme.onPrimary
                    : (dayKindColor ?? colorScheme.onSurface),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class WeekCalendarTimeAxis extends StatelessWidget {
  const WeekCalendarTimeAxis({super.key, required this.hourHeight});

  final double hourHeight;

  @override
  Widget build(BuildContext context) {
    // Callers slide this whole axis on every scroll tick; its own layer lets
    // that be a translation instead of repainting every hour label.
    return RepaintBoundary(
      child: Stack(
        children: [
          for (var hour = 0; hour <= TimeOfDayMinutes.hoursPerDay; hour++)
            Positioned(
              top: hour * hourHeight,
              right: 8,
              child: Transform.translate(
                offset: const Offset(0, -8),
                child: Text(
                  hour == TimeOfDayMinutes.hoursPerDay
                      ? '24:00'
                      : '${hour.toString().padLeft(2, '0')}:00',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class WeekCalendarTimeGrid extends StatelessWidget {
  const WeekCalendarTimeGrid({
    super.key,
    required this.week,
    required this.now,
    required this.hourHeight,
    required this.snapIntervalMinutes,
  });

  final WeekRange week;
  final DateTime now;
  final double hourHeight;
  final int snapIntervalMinutes;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final today = CalendarDay.fromDateTime(now);
    final currentMinute =
        now.hour * TimeOfDayMinutes.minutesPerHour + now.minute;

    return CustomPaint(
      key: const ValueKey('week-calendar-time-grid'),
      painter: _TimeGridPainter(
        lineColor: colorScheme.outlineVariant,
        subIntervalLineColor: colorScheme.outlineVariant.withValues(alpha: 0.4),
        dayLineColor: colorScheme.outlineVariant,
        currentTimeColor: colorScheme.error,
        hourHeight: hourHeight,
        visibleDays: week.visibleDays,
        snapIntervalMinutes: snapIntervalMinutes,
        currentDayIndex: week.contains(today)
            ? today.differenceInDays(week.start)
            : null,
        currentMinute: currentMinute,
      ),
      child: const SizedBox.expand(),
    );
  }
}

class _TimeGridPainter extends CustomPainter {
  const _TimeGridPainter({
    required this.lineColor,
    required this.subIntervalLineColor,
    required this.dayLineColor,
    required this.currentTimeColor,
    required this.hourHeight,
    required this.visibleDays,
    required this.snapIntervalMinutes,
    required this.currentDayIndex,
    required this.currentMinute,
  });

  final Color lineColor;
  final Color subIntervalLineColor;
  final Color dayLineColor;
  final Color currentTimeColor;
  final double hourHeight;
  final int visibleDays;
  final int snapIntervalMinutes;
  final int? currentDayIndex;
  final int currentMinute;

  @override
  void paint(Canvas canvas, Size size) {
    final hourPaint = Paint()
      ..color = lineColor
      ..strokeWidth = 1;
    final dayPaint = Paint()
      ..color = dayLineColor
      ..strokeWidth = 1;

    if (snapIntervalMinutes < TimeOfDayMinutes.minutesPerHour) {
      final subIntervalPaint = Paint()
        ..color = subIntervalLineColor
        ..strokeWidth = 1;
      final pixelsPerMinute = hourHeight / TimeOfDayMinutes.minutesPerHour;
      for (
        var minute = snapIntervalMinutes;
        minute < TimeOfDayMinutes.minutesPerDay;
        minute += snapIntervalMinutes
      ) {
        if (minute % TimeOfDayMinutes.minutesPerHour == 0) {
          continue;
        }
        final y = minute * pixelsPerMinute;
        canvas.drawLine(Offset(0, y), Offset(size.width, y), subIntervalPaint);
      }
    }

    for (var hour = 0; hour <= TimeOfDayMinutes.hoursPerDay; hour++) {
      final y = hour * hourHeight;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), hourPaint);
    }

    final dayWidth = size.width / visibleDays;
    for (var day = 0; day <= visibleDays; day++) {
      final x = day * dayWidth;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), dayPaint);
    }

    final currentDayIndex = this.currentDayIndex;
    if (currentDayIndex == null) {
      return;
    }

    final currentY =
        currentMinute * (hourHeight / TimeOfDayMinutes.minutesPerHour);
    final currentStartX = currentDayIndex * dayWidth;
    final currentEndX = currentStartX + dayWidth;
    final currentPaint = Paint()
      ..color = currentTimeColor
      ..strokeWidth = 2;
    canvas.drawLine(
      Offset(currentStartX, currentY),
      Offset(currentEndX, currentY),
      currentPaint,
    );
    canvas.drawCircle(Offset(currentStartX + 4, currentY), 4, currentPaint);
  }

  @override
  bool shouldRepaint(_TimeGridPainter oldDelegate) {
    return oldDelegate.lineColor != lineColor ||
        oldDelegate.subIntervalLineColor != subIntervalLineColor ||
        oldDelegate.dayLineColor != dayLineColor ||
        oldDelegate.currentTimeColor != currentTimeColor ||
        oldDelegate.hourHeight != hourHeight ||
        oldDelegate.visibleDays != visibleDays ||
        oldDelegate.snapIntervalMinutes != snapIntervalMinutes ||
        oldDelegate.currentDayIndex != currentDayIndex ||
        oldDelegate.currentMinute != currentMinute;
  }
}
