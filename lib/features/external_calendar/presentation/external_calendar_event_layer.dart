import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/time/time.dart';
import '../application/external_calendar_providers.dart';
import '../domain/external_calendar.dart';
import '../domain/external_calendar_layout.dart';

/// Height reserved for one day's all-day events under the date header.
/// Follows the text size, like the header above it.
double externalCalendarAllDayRowHeight(BuildContext context) =>
    8 + MediaQuery.textScalerOf(context).scale(16);

/// Draws the device calendar's timed events behind the wake plans.
///
/// Must be a child of the grid's [Stack]. It ignores pointers, so tapping an
/// event still creates a wake plan at that time.
class ExternalCalendarEventLayer extends ConsumerWidget {
  const ExternalCalendarEventLayer({
    super.key,
    required this.range,
    required this.pixelsPerMinute,
    required this.dayWidth,
    this.continuous = false,
  });

  final WeekRange range;
  final double pixelsPerMinute;
  final double dayWidth;

  /// See [externalCalendarEventBlocks].
  final bool continuous;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final blocks = externalCalendarEventBlocks(
      range: range,
      events: watchExternalCalendarEvents(ref, range),
      continuous: continuous,
    );
    return Positioned.fill(
      child: IgnorePointer(
        child: Stack(
          children: [
            for (final block in blocks)
              Positioned(
                left:
                    block.dayIndex * dayWidth +
                    block.laneIndex * dayWidth / block.laneCount,
                top: block.topMinute * pixelsPerMinute,
                width: dayWidth / block.laneCount,
                height: block.durationMinutes * pixelsPerMinute,
                child: _EventBlock(event: block.event),
              ),
          ],
        ),
      ),
    );
  }
}

class _EventBlock extends StatelessWidget {
  const _EventBlock({required this.event});

  final TimedCalendarEvent event;

  @override
  Widget build(BuildContext context) {
    final localizations = MaterialLocalizations.of(context);
    String time(DateTime value) => localizations.formatTimeOfDay(
      TimeOfDay.fromDateTime(value),
      alwaysUse24HourFormat: true,
    );

    return Semantics(
      label:
          '${event.displayTitle}, ${time(event.startAt)} to '
          '${time(event.endAt)}',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.all(1),
        child: _EventSurface(
          color: Color(event.color),
          child: Text(
            event.displayTitle,
            overflow: TextOverflow.fade,
            style: Theme.of(
              context,
            ).textTheme.labelSmall?.copyWith(height: 1.12),
          ),
        ),
      ),
    );
  }
}

/// One day's all-day events: the first title, and how many more there are.
/// Tapping shows every title.
class ExternalCalendarAllDayCell extends ConsumerWidget {
  const ExternalCalendarAllDayCell({super.key, required this.day});

  final CalendarDay day;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final events = [
      for (final event in watchExternalCalendarEvents(
        ref,
        WeekRange(start: day, visibleDays: 1),
      ))
        if (event is AllDayCalendarEvent && event.occursOn(day)) event,
    ];
    if (events.isEmpty) {
      return SizedBox(height: externalCalendarAllDayRowHeight(context));
    }

    final style = Theme.of(context).textTheme.labelSmall;
    return SizedBox(
      height: externalCalendarAllDayRowHeight(context),
      child: Tooltip(
        message: events.map((event) => event.displayTitle).join('\n'),
        triggerMode: TooltipTriggerMode.tap,
        // The tooltip already reads out every title.
        child: ExcludeSemantics(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(1, 0, 1, 4),
            child: _EventSurface(
              color: Color(events.first.color),
              child: LayoutBuilder(
                builder: (context, constraints) => Row(
                  children: [
                    Expanded(
                      child: Text(
                        events.first.displayTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: style,
                      ),
                    ),
                    if (events.length > 1)
                      // Large text can make even this wider than a day.
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: constraints.maxWidth,
                        ),
                        child: Text(
                          '+${events.length - 1}',
                          maxLines: 1,
                          style: style,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Translucent, so the hour lines and the current time stay visible.
class _EventSurface extends StatelessWidget {
  const _EventSurface({required this.color, required this.child});

  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.22),
          border: Border(left: BorderSide(color: color, width: 3)),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(6, 2, 2, 0),
          child: child,
        ),
      ),
    );
  }
}
