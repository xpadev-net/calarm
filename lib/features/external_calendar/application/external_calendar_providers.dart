import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/time/time.dart';
import '../../wake_plan/data/wake_plan_data.dart';
import '../data/device_calendar_gateway.dart';
import '../data/external_calendar_settings_repository.dart';
import '../domain/external_calendar.dart';

final deviceCalendarGatewayProvider = Provider<DeviceCalendarGateway>(
  (ref) => const MethodChannelDeviceCalendarGateway(),
);

final externalCalendarSettingsRepositoryProvider =
    FutureProvider<ExternalCalendarSettingsRepository>((ref) async {
      return ExternalCalendarSettingsRepository(
        await ref.watch(appWakePlanDatabaseProvider.future),
      );
    });

class ExternalCalendarState {
  const ExternalCalendarState({
    required this.settings,
    this.permission = CalendarPermissionStatus.notDetermined,
    this.calendars = const [],
    this.loadFailed = false,
  });

  final ExternalCalendarSettings settings;
  final CalendarPermissionStatus permission;
  final List<ExternalCalendar> calendars;

  /// Whether the device's calendars could not be read.
  final bool loadFailed;

  bool get isActive =>
      settings.isEnabled && permission == CalendarPermissionStatus.granted;

  Set<String> get selectedCalendarIds {
    return settings.selectedCalendarIds ??
        {
          for (final calendar in calendars)
            if (calendar.isVisible) calendar.id,
        };
  }
}

final externalCalendarProvider =
    AsyncNotifierProvider<ExternalCalendarController, ExternalCalendarState>(
      ExternalCalendarController.new,
      retry: (_, _) => null,
    );

class ExternalCalendarController extends AsyncNotifier<ExternalCalendarState> {
  Future<void> _tail = Future.value();

  @override
  Future<ExternalCalendarState> build() async {
    final repository = await ref.watch(
      externalCalendarSettingsRepositoryProvider.future,
    );
    return _load(await repository.fetch());
  }

  /// Turning this on is the only thing that ever prompts for calendar access.
  Future<void> setEnabled(bool isEnabled) {
    return _enqueue(() async {
      final gateway = ref.read(deviceCalendarGatewayProvider);
      if (isEnabled &&
          await gateway.requestPermission() !=
              CalendarPermissionStatus.granted) {
        final current = await future;
        state = AsyncData(
          ExternalCalendarState(
            settings: current.settings,
            permission: await gateway.getPermissionStatus(),
          ),
        );
        return;
      }
      final current = await future;
      await _save(
        ExternalCalendarSettings(
          isEnabled: isEnabled,
          selectedCalendarIds: current.settings.selectedCalendarIds,
        ),
      );
    });
  }

  Future<void> setCalendarSelected(String calendarId, bool isSelected) {
    return _enqueue(() async {
      final current = await future;
      final ids = {...current.selectedCalendarIds};
      if (isSelected) {
        ids.add(calendarId);
      } else {
        ids.remove(calendarId);
      }
      await _save(
        ExternalCalendarSettings(
          isEnabled: current.settings.isEnabled,
          selectedCalendarIds: ids,
        ),
      );
    });
  }

  /// Picks up permission, account and event changes made outside the app.
  Future<void> refresh() {
    return _enqueue(() async {
      if (state.hasError) {
        ref.invalidateSelf();
        await future;
        return;
      }
      final current = await future;
      if (!current.settings.isEnabled) {
        // Access may have been granted in the OS settings after a denial;
        // don't keep telling the user that it is off.
        if (current.permission == CalendarPermissionStatus.denied &&
            await ref
                    .read(deviceCalendarGatewayProvider)
                    .getPermissionStatus() !=
                CalendarPermissionStatus.denied) {
          state = AsyncData(ExternalCalendarState(settings: current.settings));
        }
        return;
      }
      // Always a new state object, so loaded events are fetched again too.
      state = AsyncData(
        await _load(current.settings, fallback: current.calendars),
      );
    });
  }

  Future<void> _save(ExternalCalendarSettings settings) async {
    final repository = await ref.read(
      externalCalendarSettingsRepositoryProvider.future,
    );
    await repository.save(settings);
    state = AsyncData(
      await _load(settings, fallback: state.value?.calendars ?? const []),
    );
  }

  /// A failure is part of the state: the saved settings stay usable then.
  /// [fallback] are the calendars to keep showing then.
  Future<ExternalCalendarState> _load(
    ExternalCalendarSettings settings, {
    List<ExternalCalendar> fallback = const [],
  }) async {
    if (!settings.isEnabled) {
      return ExternalCalendarState(settings: settings);
    }
    final gateway = ref.read(deviceCalendarGatewayProvider);
    var permission = CalendarPermissionStatus.notDetermined;
    try {
      permission = await gateway.getPermissionStatus();
      return ExternalCalendarState(
        settings: settings,
        permission: permission,
        calendars: permission == CalendarPermissionStatus.granted
            ? await gateway.listCalendars()
            : const [],
      );
    } catch (error) {
      debugPrint('Could not load calendars: $error');
      return ExternalCalendarState(
        settings: settings,
        permission: permission,
        calendars: fallback,
        loadFailed: true,
      );
    }
  }

  // Serialized so that quick taps build on each other's result.
  Future<void> _enqueue(Future<void> Function() operation) {
    final result = _tail.then((_) => operation());
    _tail = result.catchError((Object _) {});
    return result;
  }
}

typedef CalendarMonth = ({int year, int month});

/// Events are loaded month by month, since the calendar scrolls endlessly.
final externalCalendarMonthEventsProvider = FutureProvider.autoDispose
    .family<List<ExternalCalendarEvent>, CalendarMonth>((ref, month) async {
      final state = await ref.watch(externalCalendarProvider.future);
      final calendarIds = state.selectedCalendarIds;
      if (!state.isActive || calendarIds.isEmpty) {
        return const [];
      }
      try {
        return await ref
            .read(deviceCalendarGatewayProvider)
            .fetchEvents(
              start: DateTime(month.year, month.month),
              end: DateTime(month.year, month.month + 1),
              calendarIds: calendarIds,
            );
      } catch (error) {
        debugPrint('Could not load calendar events for $month: $error');
        rethrow;
      }
    }, retry: (_, _) => null);

/// Whether the last attempt to read the events of [day] failed. Events kept
/// from before may belong to another calendar selection, so they don't count.
bool watchExternalCalendarFailure(WidgetRef ref, CalendarDay day) {
  if (ref.watch(externalCalendarProvider).value?.loadFailed ?? false) {
    return true;
  }
  return ref
      .watch(
        externalCalendarMonthEventsProvider((year: day.year, month: day.month)),
      )
      .hasError;
}

/// The loaded events of every month [range] touches. May include events
/// outside of [range], and an event spanning two months only once.
List<ExternalCalendarEvent> watchExternalCalendarEvents(
  WidgetRef ref,
  WeekRange range,
) {
  final months = {
    for (final day in range.days) (year: day.year, month: day.month),
  };
  // While a month reloads, or after that failed, it still has the events of
  // the previous selection.
  final calendarIds =
      ref.watch(externalCalendarProvider).value?.selectedCalendarIds ??
      const <String>{};
  final seen = <Object>{};
  return [
    for (final month in months)
      for (final event
          in ref.watch(externalCalendarMonthEventsProvider(month)).value ??
              const <ExternalCalendarEvent>[])
        // Recurring instances share an id, so the start is part of the key.
        if (calendarIds.contains(event.calendarId) &&
            seen.add((
              event.calendarId,
              event.id,
              switch (event) {
                TimedCalendarEvent(:final startAt) => startAt,
                AllDayCalendarEvent(:final startDay) => startDay,
              },
            )))
          event,
  ];
}
