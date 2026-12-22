import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/calarm_panel.dart';
import '../application/external_calendar_providers.dart';
import '../domain/external_calendar.dart';

class ExternalCalendarSettingsPanel extends ConsumerWidget {
  const ExternalCalendarSettingsPanel({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final calendar = ref.watch(externalCalendarProvider);
    final state = calendar.value;
    final controller = ref.read(externalCalendarProvider.notifier);

    return CalarmPanel(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Google Calendar', style: theme.textTheme.titleMedium),
          SwitchListTile(
            key: const ValueKey('external-calendar-switch'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Show calendar events'),
            subtitle: const Text(
              'Reads calendars synced to this device. Events are never '
              'changed or sent anywhere.',
            ),
            value: state?.settings.isEnabled ?? false,
            onChanged: state == null
                ? null
                : (value) => _run(context, controller.setEnabled(value)),
          ),
          if (calendar.hasError || (state?.loadFailed ?? false)) ...[
            Text(
              'Could not load calendars.',
              style: TextStyle(color: theme.colorScheme.error),
            ),
            TextButton(
              onPressed: () => ref.invalidate(externalCalendarProvider),
              child: const Text('Try again'),
            ),
          ] else if (state != null)
            ..._details(context, ref, state),
        ],
      ),
    );
  }

  List<Widget> _details(
    BuildContext context,
    WidgetRef ref,
    ExternalCalendarState state,
  ) {
    final errorStyle = TextStyle(color: Theme.of(context).colorScheme.error);
    switch (state.permission) {
      case CalendarPermissionStatus.denied:
        return [
          Text(
            'Calendar access is off. Allow it in the app settings to show '
            'events.',
            style: errorStyle,
          ),
          TextButton(
            onPressed: () => _run(
              context,
              ref.read(deviceCalendarGatewayProvider).openSettings(),
            ),
            child: const Text('Open app settings'),
          ),
        ];
      case CalendarPermissionStatus.unavailable:
        return [
          Text(
            'Calendars are not available on this device.',
            style: errorStyle,
          ),
        ];
      case CalendarPermissionStatus.notDetermined:
        // On while undecided: the OS privacy settings were reset.
        if (!state.settings.isEnabled) {
          return const [];
        }
        return [
          Text('Calendar access is needed to show events.', style: errorStyle),
          TextButton(
            onPressed: () => _run(
              context,
              ref.read(externalCalendarProvider.notifier).setEnabled(true),
            ),
            child: const Text('Allow access'),
          ),
        ];
      case CalendarPermissionStatus.granted:
        break;
    }
    if (!state.isActive) {
      return const [];
    }

    final selectedIds = state.selectedCalendarIds;
    return [
      if (!state.calendars.any((calendar) => calendar.isGoogle))
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 8),
          child: Text(
            'No Google account was recognized. Add it in the device settings '
            'with calendar sync turned on, or pick its calendars below.',
          ),
        ),
      for (final calendar in state.calendars)
        CheckboxListTile(
          key: ValueKey('external-calendar-${calendar.id}'),
          dense: true,
          contentPadding: EdgeInsets.zero,
          secondary: Icon(Icons.circle, size: 14, color: Color(calendar.color)),
          title: Text(calendar.name),
          subtitle: calendar.accountName == calendar.name
              ? null
              : Text(calendar.accountName),
          value: selectedIds.contains(calendar.id),
          onChanged: (value) => _run(
            context,
            ref
                .read(externalCalendarProvider.notifier)
                .setCalendarSelected(calendar.id, value ?? false),
          ),
        ),
    ];
  }
}

Future<void> _run(BuildContext context, Future<void> action) async {
  try {
    await action;
  } on Object catch (error) {
    debugPrint('Calendar settings action failed: $error');
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not update calendar settings.')),
      );
    }
  }
}
