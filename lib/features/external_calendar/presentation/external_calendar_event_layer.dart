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
    this.stacked = false,
  });

  final WeekRange range;
  final double pixelsPerMinute;
  final double dayWidth;

  /// Whether the days run on below each other instead of side by side.
  final bool stacked;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final blocks = externalCalendarEventBlocks(
      range: range,
      events: watchExternalCalendarEvents(ref, range),
    );
    final dayHeight = TimeOfDayMinutes.minutesPerDay * pixelsPerMinute;
    return Positioned.fill(
      child: IgnorePointer(
        child: Stack(
          children: [
            for (final block in blocks)
              Positioned(
                left:
                    (stacked ? 0 : block.dayIndex * dayWidth) +
                    block.laneIndex * dayWidth / block.laneCount,
                top:
                    (stacked ? block.dayIndex * dayHeight : 0) +
                    block.topMinute * pixelsPerMinute,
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

    final startDate = localizations.formatMediumDate(event.startAt);
    final endDate = localizations.formatMediumDate(event.endAt);
    final end = endDate == startDate
        ? time(event.endAt)
        : '$endDate, ${time(event.endAt)}';

    return Semantics(
      // Otherwise every event merges into the grid's own tap node.
      container: true,
      label:
          '${event.displayTitle}, $startDate, ${time(event.startAt)} to $end',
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
/// Tapping lists them all.
class ExternalCalendarAllDayCell extends ConsumerWidget {
  const ExternalCalendarAllDayCell({super.key, required this.day});

  final CalendarDay day;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (watchExternalCalendarFailure(ref, day)) {
      return const _LoadFailure();
    }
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
    final titles = events.map((event) => event.displayTitle).join(', ');
    final date = MaterialLocalizations.of(
      context,
    ).formatMediumDate(DateTime(day.year, day.month, day.day));
    return SizedBox(
      height: externalCalendarAllDayRowHeight(context),
      child: Semantics(
        container: true,
        button: true,
        label: 'All day, $date: $titles',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => showModalBottomSheet<void>(
            context: context,
            showDragHandle: true,
            isScrollControlled: true,
            useSafeArea: true,
            builder: (context) => _AllDayEventList(date: date, events: events),
          ),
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
      ),
    );
  }
}

class _AllDayEventList extends StatelessWidget {
  const _AllDayEventList({required this.date, required this.events});

  final String date;
  final List<ExternalCalendarEvent> events;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ListView(
        shrinkWrap: true,
        children: [
          ListTile(
            title: Text(date, style: Theme.of(context).textTheme.titleMedium),
          ),
          for (final event in events)
            ListTile(
              dense: true,
              leading: Icon(Icons.circle, size: 14, color: Color(event.color)),
              title: Text(event.displayTitle),
            ),
        ],
      ),
    );
  }
}

/// Keeps a day whose events could not be read from looking free.
class _LoadFailure extends ConsumerWidget {
  const _LoadFailure();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Semantics(
      container: true,
      button: true,
      label: 'Calendar events could not be loaded. Try again',
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () async {
          try {
            await ref.read(externalCalendarProvider.notifier).refresh();
          } catch (error) {
            debugPrint('Could not refresh calendar events: $error');
          }
        },
        child: SizedBox(
          width: double.infinity,
          height: externalCalendarAllDayRowHeight(context),
          child: Icon(
            Icons.sync_problem,
            size: 18,
            color: Theme.of(context).colorScheme.error,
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
