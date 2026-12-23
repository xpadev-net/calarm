import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/bootstrap/app_bootstrap.dart';
import 'core/identity/app_identity.dart';
import 'core/theme/calarm_theme.dart';
import 'core/time/time.dart';
import 'features/alarm_ringing/presentation/alarm_ringing_placeholder.dart';
import 'features/external_calendar/application/external_calendar_providers.dart';
import 'features/settings/presentation/settings_placeholder.dart';
import 'features/settings/application/alarm_health_controller.dart';
import 'features/settings/presentation/alarm_permission_gate.dart';
import 'features/settings/application/wake_plan_defaults_controller.dart';
import 'features/wake_plan/application/holiday_set_provider.dart';
import 'features/wake_plan/application/wake_plan_service_providers.dart';
import 'features/wake_plan/data/wake_plan_data.dart';
import 'features/wake_plan/presentation/wake_plan_placeholder.dart';
import 'features/week_calendar/presentation/week_calendar_placeholder.dart';

const _homeSectionGap = 8.0;
const _homeToolsButtonKey = ValueKey<String>('home-tools-button');
const _homeSectionsScrollKey = ValueKey<String>('home-sections-scroll');
const _homeToolsTooltip = 'Open alarm and settings';

final appWakePlanServiceProvider = wakePlanServiceProvider;

class CalarmApp extends ConsumerStatefulWidget {
  const CalarmApp({super.key});

  @override
  ConsumerState<CalarmApp> createState() => _CalarmAppState();
}

class _CalarmAppState extends ConsumerState<CalarmApp>
    with WidgetsBindingObserver {
  static const _holidayReconciliationRetryDelay = Duration(seconds: 30);

  var _disposed = false;
  var _lastQueuedCapabilityRevision = 0;
  Set<CalendarDay>? _lastReconciledHolidays;
  // The most recently queued holiday set whose reconciliation has not
  // started yet; keeps rebuilds from piling up identical waiting passes.
  Set<CalendarDay>? _pendingReconciliationHolidays;
  Future<void> _reconciliationTail = Future<void>.value();
  Timer? _holidayReconciliationRetryTimer;
  // A ValueNotifier rather than setState: rebuilding this widget would queue
  // another holiday pass right after a failed one.
  final _scheduleSyncFailed = ValueNotifier<bool>(false);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ref.read(wakePlanMutationCoordinatorProvider).onPlanChanged =
        _recheckScheduleSync;
  }

  @override
  void dispose() {
    _disposed = true;
    _holidayReconciliationRetryTimer?.cancel();
    _scheduleSyncFailed.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // NOTE: refreshing the alarm health on resume bumps
  // `capabilityRevision` even when the capability itself is unchanged, and
  // that bump is what queues `reconcileSchedules` (see `_queueReconciliation`).
  // This is intentional, not redundant work: plans only schedule a short
  // rolling window of occurrences (`WakePlanService._rollingScheduleDays`,
  // plus a one-occurrence weekly fallback search in `OccurrencePlanner`), and
  // nothing else periodically extends it for a session kept alive across
  // days. Do not make the revision bump conditional on a capability change
  // without giving that rolling-window top-up its own trigger.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(ref.read(alarmHealthProvider.notifier).refresh());
      unawaited(_refreshHolidaysIfStale());
      unawaited(_refreshExternalCalendar());
    }
  }

  /// The holiday cache is otherwise only checked for staleness once, when
  /// activeHolidaySetProvider first subscribes — an app session kept alive
  /// (foregrounded) for longer than the stale threshold would never
  /// re-check it. Resume is a reasonably-timed hook to also cover that.
  Future<void> _refreshHolidaysIfStale() async {
    try {
      final settings = await ref.read(wakePlanDefaultsProvider.future);
      final regions = settings.holidayRegions;
      if (regions.isEmpty) {
        return;
      }
      final repository = await ref.read(holidayRepositoryProvider.future);
      await Future.wait(regions.map(repository.refreshIfStale));
    } catch (_) {
      // Fail open: a holiday refresh failure must never disrupt resume.
    }
  }

  Future<void> _refreshExternalCalendar() async {
    try {
      await ref.read(externalCalendarProvider.notifier).refresh();
    } catch (error) {
      debugPrint('Could not refresh calendar events: $error');
    }
  }

  void _queueReconciliation(AlarmHealthState health) {
    if (_disposed ||
        health.readinessStatus != AlarmReadinessStatus.ready ||
        health.capabilityRevision <= _lastQueuedCapabilityRevision) {
      return;
    }
    _lastQueuedCapabilityRevision = health.capabilityRevision;
    unawaited(_appendReconciliation());
  }

  Future<void> _appendReconciliation() {
    return _reconciliationTail = _reconciliationTail.then(
      (_) => _runReconciliation(),
    );
  }

  /// The change may have fixed or removed what the warning is about, which
  /// only another pass can tell.
  void _recheckScheduleSync() {
    if (_disposed) {
      return;
    }
    // Checked in turn, after any earlier pass has reported.
    _reconciliationTail = _reconciliationTail.then((_) async {
      if (!_disposed && _scheduleSyncFailed.value) {
        await _runReconciliation();
      }
    });
  }

  /// Reconciliation only ever reads the *current* holiday set when it
  /// builds a plan's occurrence bundle — nothing else re-derives scheduled
  /// native alarms once holiday data changes. Without this, an alarm
  /// created (or already scheduled) before a background holiday refresh
  /// completes could keep firing on a day that's since been confirmed a
  /// holiday, for as long as the app session runs without some other event
  /// (a capability change, an edit) happening to trigger reconciliation.
  void _queueReconciliationForHolidayChange(
    AlarmHealthState health,
    Set<CalendarDay> holidays,
  ) {
    if (_disposed ||
        health.readinessStatus != AlarmReadinessStatus.ready ||
        _setEquals(
          _pendingReconciliationHolidays ?? _lastReconciledHolidays,
          holidays,
        )) {
      return;
    }
    _pendingReconciliationHolidays = holidays;
    _holidayReconciliationRetryTimer?.cancel();
    // Only commit the marker once reconciliation actually succeeds — it is
    // cleared while a pass runs and stays cleared if that pass fails, so an
    // unchanged (but still-not-reconciled) `holidays` set is retried on the
    // next build instead of being silently treated as already handled.
    // Both markers are cleared at the start of the pass, not the end: a pass
    // may already have read an older holiday snapshot, so a notification
    // arriving while it runs must still get one follow-up pass.
    _reconciliationTail = _reconciliationTail.then((_) async {
      if (identical(_pendingReconciliationHolidays, holidays)) {
        _pendingReconciliationHolidays = null;
      }
      _lastReconciledHolidays = null;
      final succeeded = await _runReconciliation();
      if (_disposed) {
        return;
      }
      if (succeeded) {
        _lastReconciledHolidays = holidays;
      } else {
        // Nothing else guarantees another rebuild will happen soon (the
        // holiday stream may have already gone quiet at this exact set) —
        // schedule a bounded retry ourselves rather than leaving alarms
        // scheduled through a holiday until some unrelated event happens
        // to trigger reconciliation again.
        _holidayReconciliationRetryTimer = Timer(
          _holidayReconciliationRetryDelay,
          () => _queueReconciliationForHolidayChange(health, holidays),
        );
      }
    });
  }

  /// Returns whether the pass ran to the end. Plans it could not register are
  /// reported through [_scheduleSyncFailed] and retried on the next resume or
  /// from the warning.
  Future<bool> _runReconciliation() async {
    if (_disposed) {
      return false;
    }
    try {
      final service = await ref.read(appWakePlanServiceProvider.future);
      if (_disposed) {
        return false;
      }
      final results = await service.reconcileSchedules();
      if (!_disposed) {
        _scheduleSyncFailed.value = results.any((result) => !result.isSuccess);
      }
      return true;
    } catch (error) {
      if (!_disposed) {
        debugPrint('Could not reconcile wake plans: $error');
        _scheduleSyncFailed.value = true;
      }
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final identity = ref.watch(appIdentityProvider);
    final alarmHealth = ref.watch(alarmHealthProvider);
    final holidays = ref.watch(activeHolidaySetProvider);
    final health = alarmHealth.value;
    if (health != null) {
      _queueReconciliation(health);
      final holidaySet = holidays.value;
      if (holidaySet != null) {
        _queueReconciliationForHolidayChange(health, holidaySet);
      }
    }

    // Every resume re-checks the capability. Keep an already-admitted home
    // mounted during that check instead of tearing the calendar down and
    // rebuilding it (losing its view mode, scroll position, and draft) each
    // time; a revoked or failed check still returns to the gate, and
    // reconciliation above still waits for the fresh result.
    final showHome =
        health != null &&
        !alarmHealth.hasError &&
        (health.readinessStatus == AlarmReadinessStatus.ready ||
            (health.isRefreshing &&
                !health.capabilityCheckFailed &&
                health.capability.isReady));

    return MaterialApp(
      title: identity.displayName,
      theme: calarmLightTheme,
      darkTheme: calarmDarkTheme,
      // Wraps the Navigator so open sheets are covered too: nothing may be
      // saved until the re-check confirms alarms can still be scheduled.
      builder: (context, child) => AbsorbPointer(
        absorbing: showHome && health.isRefreshing,
        child: child,
      ),
      home: showHome
          ? CalarmHomePage(
              scheduleSyncFailed: _scheduleSyncFailed,
              onRetryScheduleSync: _appendReconciliation,
            )
          : AlarmPermissionGate(
              state: alarmHealth.hasError ? null : health,
              onRequestPermission: () =>
                  ref.read(alarmHealthProvider.notifier).requestPermission(),
              onRetry: () => ref.read(alarmHealthProvider.notifier).refresh(),
            ),
    );
  }
}

bool _setEquals(Set<CalendarDay>? a, Set<CalendarDay> b) {
  if (a == null) {
    return false;
  }
  return a.length == b.length && a.containsAll(b);
}

class CalarmHomePage extends StatefulWidget {
  const CalarmHomePage({
    required this.scheduleSyncFailed,
    required this.onRetryScheduleSync,
    super.key,
  });

  final ValueListenable<bool> scheduleSyncFailed;
  final Future<void> Function() onRetryScheduleSync;

  @override
  State<CalarmHomePage> createState() => _CalarmHomePageState();
}

class _CalarmHomePageState extends State<CalarmHomePage> {
  int _visibleDays = 1;
  bool _draftActive = false;

  void _setVisibleDays(int visibleDays) {
    if (_visibleDays == visibleDays) {
      return;
    }
    setState(() {
      _visibleDays = visibleDays;
    });
  }

  void _setDraftActive(bool draftActive) {
    if (_draftActive == draftActive) {
      return;
    }
    setState(() {
      _draftActive = draftActive;
    });
  }

  @override
  Widget build(BuildContext context) {
    final systemBottomInset = MediaQuery.paddingOf(context).bottom;
    return Scaffold(
      extendBody: true,
      appBar: AppBar(
        toolbarHeight: 48,
        titleSpacing: 4,
        leading: Builder(
          builder: (context) {
            return IconButton(
              key: _homeToolsButtonKey,
              tooltip: _homeToolsTooltip,
              icon: const Icon(Icons.tune),
              onPressed: Scaffold.of(context).openDrawer,
            );
          },
        ),
        title: Text(
          AppIdentity.defaultDisplayName,
          style: Theme.of(context).textTheme.titleMedium,
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: _CalendarViewToggle(
              visibleDays: _visibleDays,
              enabled: !_draftActive,
              onVisibleDaysChanged: _setVisibleDays,
            ),
          ),
        ],
      ),
      drawer: Drawer(
        child: SafeArea(
          child: SingleChildScrollView(
            key: _homeSectionsScrollKey,
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _CalendarViewSection(
                  visibleDays: _visibleDays,
                  enabled: !_draftActive,
                  onVisibleDaysChanged: _setVisibleDays,
                ),
                const SizedBox(height: _homeSectionGap),
                const AlarmRingingPlaceholder(),
                const SizedBox(height: _homeSectionGap),
                const SettingsPlaceholder(),
                const SizedBox(height: _homeSectionGap),
                const WakePlanPlaceholder(),
              ],
            ),
          ),
        ),
      ),
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            ValueListenableBuilder<bool>(
              valueListenable: widget.scheduleSyncFailed,
              builder: (context, failed, _) => failed
                  ? _ScheduleSyncWarning(onRetry: widget.onRetryScheduleSync)
                  : const SizedBox.shrink(),
            ),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                child: WeekCalendarPlaceholder(
                  visibleDays: _visibleDays,
                  onDraftActiveChanged: _setDraftActive,
                  bottomPadding: systemBottomInset,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ScheduleSyncWarning extends StatefulWidget {
  const _ScheduleSyncWarning({required this.onRetry});

  final Future<void> Function() onRetry;

  @override
  State<_ScheduleSyncWarning> createState() => _ScheduleSyncWarningState();
}

class _ScheduleSyncWarningState extends State<_ScheduleSyncWarning> {
  bool _retrying = false;

  Future<void> _retry() async {
    setState(() {
      _retrying = true;
    });
    await widget.onRetry();
    if (mounted) {
      setState(() {
        _retrying = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return MaterialBanner(
      backgroundColor: colorScheme.errorContainer,
      contentTextStyle: TextStyle(color: colorScheme.onErrorContainer),
      content: const Text('Some alarms could not be registered.'),
      actions: [
        TextButton(
          onPressed: _retrying ? null : _retry,
          child: const Text('Retry'),
        ),
      ],
    );
  }
}

const _calendarViewToggleKey = ValueKey<String>('calendar-view-toggle');

class _CalendarViewToggle extends StatelessWidget {
  const _CalendarViewToggle({
    required this.visibleDays,
    required this.enabled,
    required this.onVisibleDaysChanged,
  });

  final int visibleDays;
  final bool enabled;
  final ValueChanged<int> onVisibleDaysChanged;

  static const _options = [
    (value: 1, label: '1D'),
    (value: 3, label: '3D'),
    (value: DateTime.daysPerWeek, label: '7D'),
  ];

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return SegmentedButton<int>(
      key: _calendarViewToggleKey,
      style: SegmentedButton.styleFrom(
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        padding: const EdgeInsets.symmetric(horizontal: 8),
        selectedBackgroundColor: colorScheme.secondaryContainer,
        selectedForegroundColor: colorScheme.onSecondaryContainer,
      ),
      showSelectedIcon: false,
      segments: [
        for (final option in _options)
          ButtonSegment<int>(value: option.value, label: Text(option.label)),
      ],
      selected: {visibleDays},
      onSelectionChanged: (selection) {
        final selectedValue = selection.first;
        if (selectedValue == visibleDays) {
          return;
        }
        if (!enabled) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Finish or cancel the current draft before switching views',
              ),
            ),
          );
          return;
        }
        onVisibleDaysChanged(selectedValue);
      },
    );
  }
}

const _calendarViewSectionKey = ValueKey<String>('calendar-view-section');

class _CalendarViewSection extends StatelessWidget {
  const _CalendarViewSection({
    required this.visibleDays,
    required this.enabled,
    required this.onVisibleDaysChanged,
  });

  final int visibleDays;
  final bool enabled;
  final ValueChanged<int> onVisibleDaysChanged;

  static const _options = [
    (value: 1, label: '1 day', icon: Icons.view_day_outlined),
    (value: 3, label: '3 days', icon: Icons.view_column_outlined),
    (
      value: DateTime.daysPerWeek,
      label: '7 days',
      icon: Icons.view_week_outlined,
    ),
  ];

  @override
  Widget build(BuildContext context) {
    return Column(
      key: _calendarViewSectionKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final option in _options)
          _CalendarViewOptionTile(
            key: ValueKey('calendar-view-option-${option.value}'),
            label: option.label,
            icon: option.icon,
            selected: visibleDays == option.value,
            onTap: () {
              if (!enabled) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                      'Finish or cancel the current draft before '
                      'switching views',
                    ),
                  ),
                );
                return;
              }
              onVisibleDaysChanged(option.value);
            },
          ),
      ],
    );
  }
}

class _CalendarViewOptionTile extends StatelessWidget {
  const _CalendarViewOptionTile({
    super.key,
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Material(
        color: selected ? colorScheme.secondaryContainer : Colors.transparent,
        borderRadius: const BorderRadius.all(Radius.circular(12)),
        child: InkWell(
          borderRadius: const BorderRadius.all(Radius.circular(12)),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Row(
              children: [
                Icon(
                  icon,
                  color: selected
                      ? colorScheme.onSecondaryContainer
                      : colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 24),
                Text(
                  label,
                  style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                    color: selected
                        ? colorScheme.onSecondaryContainer
                        : colorScheme.onSurface,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
