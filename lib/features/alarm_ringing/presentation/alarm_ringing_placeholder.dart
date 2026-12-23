import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/bootstrap/app_bootstrap.dart';
import '../../../core/theme/calarm_panel.dart';
import '../../../core/time/time.dart';
import '../../wake_plan/application/holiday_set_provider.dart';
import '../../wake_plan/application/wake_plan_service_providers.dart';
import '../../wake_plan/data/wake_plan_data.dart';
import '../application/alarm_ringing_controller.dart';

final alarmRingingClockProvider = wakePlanClockProvider;

final alarmRingingNativeAlarmGatewayProvider = appNativeAlarmGatewayProvider;

final alarmRingingRepositoryProvider = appWakePlanRepositoryProvider;

final alarmRingingControllerProvider = FutureProvider<AlarmRingingController>((
  ref,
) async {
  return AlarmRingingController(
    store: AlarmRingingRepositoryStore(
      await ref.watch(alarmRingingRepositoryProvider.future),
    ),
    nativeAlarmGateway: ref.watch(alarmRingingNativeAlarmGatewayProvider),
    clock: ref.watch(alarmRingingClockProvider),
    coordinator: ref.watch(wakePlanMutationCoordinatorProvider),
    holidays: () => ref.read(activeHolidaySetProvider).value ?? const {},
  );
});

// Disposed with the panel, so that reopening it never shows an old state.
final alarmRingingSnapshotProvider =
    FutureProvider.autoDispose<AlarmRingingSnapshot?>((ref) async {
      final controller = await ref.watch(alarmRingingControllerProvider.future);
      return controller.loadCurrentRinging();
    });

class AlarmRingingPlaceholder extends ConsumerStatefulWidget {
  const AlarmRingingPlaceholder({super.key});

  @override
  ConsumerState<AlarmRingingPlaceholder> createState() =>
      _AlarmRingingPlaceholderState();
}

class _AlarmRingingPlaceholderState
    extends ConsumerState<AlarmRingingPlaceholder>
    with WidgetsBindingObserver {
  // The native side does not push alarms starting or stopping, so read them
  // again while the panel is shown.
  static const _refreshInterval = Duration(seconds: 3);

  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    if (state == null || state == AppLifecycleState.resumed) {
      _startRefreshing();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refresh();
      _startRefreshing();
    } else {
      _refreshTimer?.cancel();
    }
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _startRefreshing() {
    _refreshTimer?.cancel();
    _refreshTimer = Timer.periodic(_refreshInterval, (_) => _refresh());
  }

  void _refresh() {
    // Restarting an unfinished load could keep it from ever finishing.
    if (!ref.read(alarmRingingSnapshotProvider).isLoading) {
      ref.invalidate(alarmRingingSnapshotProvider);
    }
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = ref.watch(alarmRingingSnapshotProvider);
    return snapshot.when(
      data: (snapshot) {
        if (snapshot == null) {
          return const AlarmRingingEmptyState();
        }
        return AlarmRingingScreen(
          // A stop error belongs to the alarm it happened on.
          key: ValueKey(snapshot.currentOccurrence.id),
          snapshot: snapshot,
          now: ref.watch(alarmRingingClockProvider)(),
          onStop: () async {
            final controller = await ref.read(
              alarmRingingControllerProvider.future,
            );
            final result = await controller.dismissCurrent(
              snapshot.currentOccurrence.id,
            );
            if (result == AlarmDismissResult.dismissed ||
                result == AlarmDismissResult.alreadyDismissed) {
              ref.invalidate(alarmRingingSnapshotProvider);
            }
            return result;
          },
        );
      },
      loading: () => const _FeatureTile(
        title: 'Alarm ringing',
        subtitle: 'Checking active alarms...',
      ),
      error: (error, stackTrace) {
        debugPrint('Alarm ringing provider failed: $error');
        return const _FeatureTile(
          title: 'Alarm ringing',
          subtitle: 'Could not load active alarm state.',
        );
      },
    );
  }
}

class AlarmRingingEmptyState extends StatelessWidget {
  const AlarmRingingEmptyState({super.key});

  @override
  Widget build(BuildContext context) {
    return const _FeatureTile(
      title: 'Alarm ringing',
      subtitle: 'No alarm is ringing.',
    );
  }
}

class AlarmRingingScreen extends StatefulWidget {
  const AlarmRingingScreen({
    required this.snapshot,
    required this.now,
    required this.onStop,
    super.key,
  });

  final AlarmRingingSnapshot snapshot;
  final DateTime now;
  final Future<AlarmDismissResult> Function() onStop;

  @override
  State<AlarmRingingScreen> createState() => _AlarmRingingScreenState();
}

class _AlarmRingingScreenState extends State<AlarmRingingScreen> {
  bool _stopping = false;
  String? _errorText;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final snapshot = widget.snapshot;

    return CalarmPanel(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('Alarm ringing', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 12),
          _RingingMetric(
            label: 'Current time',
            value: _formatDateTime(widget.now),
          ),
          _RingingMetric(
            label: 'Wake target',
            value: _formatTime(_deviceTargetTime(snapshot)),
          ),
          _RingingMetric(
            label: 'Alarm',
            value: '${snapshot.occurrenceIndex} of ${snapshot.occurrenceCount}',
          ),
          _RingingMetric(
            label: 'Next scheduled',
            value: snapshot.nextScheduledAt == null
                ? 'None'
                : _formatDateTime(
                    snapshot.wakePlan.instantOf(snapshot.nextScheduledAt!),
                  ),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _stopping ? null : _stopCurrentAlarm,
            icon: _stopping
                ? const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.stop),
            label: const Text('Stop current alarm'),
          ),
          if (_errorText != null) ...[
            const SizedBox(height: 8),
            Text(_errorText!, style: TextStyle(color: colorScheme.error)),
          ],
        ],
      ),
    );
  }

  Future<void> _stopCurrentAlarm() async {
    setState(() {
      _stopping = true;
      _errorText = null;
    });

    final AlarmDismissResult result;
    try {
      result = await widget.onStop();
    } catch (error, stackTrace) {
      debugPrint('Could not stop current alarm: $error');
      debugPrintStack(stackTrace: stackTrace);
      if (!mounted) {
        return;
      }
      setState(() {
        _errorText = 'Could not stop the current alarm. Try again.';
        _stopping = false;
      });
      return;
    }

    if (!mounted) {
      return;
    }

    switch (result) {
      case AlarmDismissResult.dismissed:
      case AlarmDismissResult.alreadyDismissed:
        setState(() {
          _stopping = false;
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('Current alarm stopped.')));
      case AlarmDismissResult.notFound:
        setState(() {
          _errorText = 'Could not find the current alarm.';
          _stopping = false;
        });
      case AlarmDismissResult.notRinging:
        setState(() {
          _errorText = 'This alarm is no longer ringing.';
          _stopping = false;
        });
      case AlarmDismissResult.nativeCancelFailed:
        setState(() {
          _errorText = 'Could not stop the native alarm. Try again.';
          _stopping = false;
        });
    }
  }
}

class _RingingMetric extends StatelessWidget {
  const _RingingMetric({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(label, style: Theme.of(context).textTheme.bodyMedium),
          ),
          const SizedBox(width: 12),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
        ],
      ),
    );
  }
}

class _FeatureTile extends StatelessWidget {
  const _FeatureTile({required this.title, required this.subtitle});

  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    return CalarmPanel(
      child: ListTile(title: Text(title), subtitle: Text(subtitle)),
    );
  }
}

String _formatDateTime(DateTime value) {
  final month = value.month.toString().padLeft(2, '0');
  final day = value.day.toString().padLeft(2, '0');
  return '$month/$day ${_formatClock(value.hour, value.minute)}';
}

TimeOfDayMinutes _deviceTargetTime(AlarmRingingSnapshot snapshot) {
  final plan = snapshot.wakePlan;
  if (snapshot.movedTargetAt case final moved?) {
    return plan.deviceWallClock(moved.day, moved.time).time;
  }
  final rings = snapshot.currentOccurrence.scheduledAt;
  // An alarm later in the day than the target belongs to the next day's.
  final targetDay = rings.time.compareTo(plan.targetTime) > 0
      ? rings.day.addDays(1)
      : rings.day;
  return plan.deviceWallClock(targetDay).time;
}

String _formatTime(TimeOfDayMinutes value) {
  final hour = value.minutesSinceMidnight ~/ TimeOfDayMinutes.minutesPerHour;
  final minute = value.minutesSinceMidnight % TimeOfDayMinutes.minutesPerHour;
  return _formatClock(hour, minute);
}

String _formatClock(int hour, int minute) {
  return '${hour.toString().padLeft(2, '0')}:'
      '${minute.toString().padLeft(2, '0')}';
}
