import '../../../core/platform/native_alarm_gateway.dart';
import '../../../core/time/time.dart';
import '../../wake_plan/application/occurrence_planner.dart';
import '../../wake_plan/application/wake_plan_service.dart';
import '../../wake_plan/data/wake_plan_data.dart';
import '../../wake_plan/domain/wake_plan_domain.dart';

typedef AlarmRingingClock = DateTime Function();

class AlarmRingingController {
  /// Only alarms due during this recent window can be surfaced or dismissed.
  /// The newest due occurrence wins ties before the stable occurrence id.
  static const Duration currentAlarmDueWindow = Duration(minutes: 15);

  AlarmRingingController({
    required this.store,
    required this.nativeAlarmGateway,
    required this.coordinator,
    AlarmRingingClock? clock,
    this.holidays = _noHolidays,
  }) : _clock = clock ?? DateTime.now;

  static Set<CalendarDay> _noHolidays() => const {};

  final AlarmRingingStore store;
  final NativeAlarmGateway nativeAlarmGateway;
  final WakePlanMutationCoordinator coordinator;
  final AlarmRingingClock _clock;

  /// The holidays that scheduling skips.
  final Set<CalendarDay> Function() holidays;

  Future<AlarmRingingSnapshot?> loadCurrentRinging() async {
    await coordinator.run(_replayPendingDismissals);
    final native = await _loadNativeState();
    final now = _clock();
    // An alarm can ring past the point its one-time plan becomes history.
    final plans = await store.fetchWakePlans(
      now: now,
      includeExpiredOneTimeHistory: native.ringing.isNotEmpty,
    );
    final snapshots = <AlarmRingingSnapshot>[];

    for (final plan in plans) {
      final occurrences = await store.fetchOccurrencesForPlan(plan.id);
      final active = _selectActiveOccurrence(
        occurrences,
        now,
        plan.timeZoneId,
        native,
      );
      if (active == null) {
        continue;
      }
      snapshots.add(
        _snapshotFor(
          plan: plan,
          current: active,
          occurrences: occurrences,
          exceptions: await store.fetchExceptionsForPlan(plan.id),
        ),
      );
    }

    snapshots.sort((left, right) {
      final priorityComparison = _activePriority(
        left.currentOccurrence,
        native,
      ).compareTo(_activePriority(right.currentOccurrence, native));
      if (priorityComparison != 0) {
        return priorityComparison;
      }
      return _compareCurrentOccurrences(
        left.currentOccurrence,
        right.currentOccurrence,
        leftTimeZoneId: left.wakePlan.timeZoneId,
        rightTimeZoneId: right.wakePlan.timeZoneId,
      );
    });
    return snapshots.firstOrNull;
  }

  Future<AlarmDismissResult> dismissCurrent(String occurrenceId) {
    return coordinator.run(() => _dismissCurrent(occurrenceId));
  }

  Future<AlarmDismissResult> _dismissCurrent(String occurrenceId) async {
    final pending = await store.fetchPendingAlarmOccurrenceDismissal(
      occurrenceId,
    );
    if (pending != null) {
      return _resumePendingDismissal(pending);
    }

    final occurrence = await store.fetchAlarmOccurrence(occurrenceId);
    if (occurrence == null) {
      return AlarmDismissResult.notFound;
    }
    if (occurrence.status == AlarmOccurrenceStatus.dismissed) {
      return AlarmDismissResult.alreadyDismissed;
    }

    final now = _clock();
    final plans = await store.fetchWakePlans(
      now: now,
      includeExpiredOneTimeHistory: true,
    );
    final timeZoneId = plans
        .where((plan) => plan.id == occurrence.wakePlanId)
        .firstOrNull
        ?.timeZoneId;
    final native = await _loadNativeState();
    if (!_isActive(occurrence, now, timeZoneId, native)) {
      return AlarmDismissResult.notRinging;
    }

    final preparation = await store.prepareAlarmOccurrenceDismissal(
      occurrenceId: occurrence.id,
      expectedPlatformAlarmId: occurrence.platformAlarmId,
      requestedAt: now,
    );
    return _completePreparation(preparation);
  }

  Future<AlarmDismissResult> _completePreparation(
    AlarmOccurrenceDismissalPreparation preparation,
  ) async {
    switch (preparation.status) {
      case AlarmOccurrenceDismissalPreparationStatus.ready:
        return _completePendingDismissal(preparation.intent!);
      case AlarmOccurrenceDismissalPreparationStatus.notFound:
        return AlarmDismissResult.notFound;
      case AlarmOccurrenceDismissalPreparationStatus.alreadyDismissed:
        return AlarmDismissResult.alreadyDismissed;
      case AlarmOccurrenceDismissalPreparationStatus.noLongerEligible:
        return AlarmDismissResult.notRinging;
    }
  }

  Future<void> _replayPendingDismissals() async {
    final pending = await store.fetchPendingAlarmOccurrenceDismissals();
    for (final intent in pending) {
      try {
        await _resumePendingDismissal(intent);
      } catch (_) {
        // Keep a failed intent durable without preventing later exact intents
        // from being replayed during the same load.
      }
    }
  }

  Future<AlarmDismissResult> _resumePendingDismissal(
    AlarmOccurrenceDismissalIntent intent,
  ) async {
    if (intent.occurrence.platformAlarmId == null ||
        intent.occurrence.platformAlarmId == intent.platformAlarmId) {
      return _completePendingDismissal(intent);
    }
    return _completePreparation(
      await store.prepareAlarmOccurrenceDismissal(
        occurrenceId: intent.occurrence.id,
        expectedPlatformAlarmId: intent.occurrence.platformAlarmId,
        requestedAt: _clock(),
      ),
    );
  }

  Future<AlarmDismissResult> _completePendingDismissal(
    AlarmOccurrenceDismissalIntent intent,
  ) async {
    if (!await _cancelledOrAuthoritativelyAbsent(intent)) {
      return AlarmDismissResult.nativeCancelFailed;
    }
    await store.completeAlarmOccurrenceDismissal(
      intent: intent,
      dismissedAt: _clock(),
    );
    return AlarmDismissResult.dismissed;
  }

  Future<bool> _cancelledOrAuthoritativelyAbsent(
    AlarmOccurrenceDismissalIntent intent,
  ) async {
    final platformAlarmId = intent.platformAlarmId;
    if (platformAlarmId == null) {
      return true;
    }
    final request = NativeAlarmCancelRequest(
      occurrenceId: intent.occurrence.id,
      reservationId: intent.occurrence.reservationId,
      reservationGeneration: intent.occurrence.reservationGeneration,
      platformAlarmId: platformAlarmId,
    );
    try {
      final cancelResult = await nativeAlarmGateway.cancelOccurrences([
        request,
      ]);
      if (cancelResult.isSuccess) {
        return true;
      }
    } catch (_) {
      // A lost reply can follow a completed native cancellation. Authoritative
      // inventory below distinguishes that case from a pre-effect failure.
    }

    try {
      final inventory = await nativeAlarmGateway.getInventory();
      if (!inventory.isSuccess) {
        return false;
      }
      return !inventory.rows.any(
        (row) =>
            row.reservationId == request.reservationId ||
            row.occurrenceId == request.occurrenceId ||
            row.platformAlarmId == request.platformAlarmId,
      );
    } catch (_) {
      return false;
    }
  }

  /// What the platform knows before reconciliation writes it to the store.
  Future<_NativeAlarmState> _loadNativeState() async {
    var ringing = const <String>{};
    var stopped = const <String>{};
    try {
      final inventory = await nativeAlarmGateway.getInventory();
      ringing = {
        for (final row in inventory.rows)
          if (row.status == NativeAlarmReservationStatus.ringing)
            row.platformAlarmId,
      };
    } catch (_) {
      // The stored occurrences still tell what is due.
    }
    try {
      stopped = {
        for (final event in await nativeAlarmGateway.fetchAlarmEvents())
          if (event.type == NativeAlarmEventType.dismissed)
            event.platformAlarmId,
      };
    } catch (_) {
      // As above.
    }
    return _NativeAlarmState(ringing: ringing, stopped: stopped);
  }

  /// Whether the occurrence can be surfaced and dismissed now.
  bool _isActive(
    AlarmOccurrence occurrence,
    DateTime now,
    String? timeZoneId,
    _NativeAlarmState native,
  ) {
    if (occurrence.status != AlarmOccurrenceStatus.scheduled &&
        occurrence.status != AlarmOccurrenceStatus.ringing) {
      return false;
    }
    // A stop may arrive after the inventory was read, so it wins.
    if (native.stopped.contains(occurrence.platformAlarmId)) {
      return false;
    }
    // The platform may deliver late, after the due window has passed.
    return native.ringing.contains(occurrence.platformAlarmId) ||
        _isWithinCurrentDueWindow(occurrence, now, timeZoneId);
  }

  AlarmOccurrence? _selectActiveOccurrence(
    List<AlarmOccurrence> occurrences,
    DateTime now,
    String? timeZoneId,
    _NativeAlarmState native,
  ) {
    int compare(AlarmOccurrence left, AlarmOccurrence right) {
      final priorityComparison = _activePriority(
        left,
        native,
      ).compareTo(_activePriority(right, native));
      return priorityComparison != 0
          ? priorityComparison
          : _compareCurrentOccurrences(
              left,
              right,
              leftTimeZoneId: timeZoneId,
              rightTimeZoneId: timeZoneId,
            );
    }

    final active =
        occurrences
            .where(
              (occurrence) => _isActive(occurrence, now, timeZoneId, native),
            )
            .toList(growable: false)
          ..sort(compare);
    return active.firstOrNull;
  }

  int _activePriority(AlarmOccurrence occurrence, _NativeAlarmState native) {
    return occurrence.status == AlarmOccurrenceStatus.ringing ||
            native.ringing.contains(occurrence.platformAlarmId)
        ? 0
        : 1;
  }

  bool _isWithinCurrentDueWindow(
    AlarmOccurrence occurrence,
    DateTime now,
    String? timeZoneId,
  ) {
    final activeAt = _activeAt(occurrence, timeZoneId);
    return !activeAt.isAfter(now) &&
        !activeAt.isBefore(now.subtract(currentAlarmDueWindow));
  }

  DateTime _activeAt(AlarmOccurrence occurrence, String? timeZoneId) {
    return occurrence.status == AlarmOccurrenceStatus.ringing
        ? occurrence.firedAt!
        : instantInZone(occurrence.scheduledAt, timeZoneId);
  }

  int _compareCurrentOccurrences(
    AlarmOccurrence left,
    AlarmOccurrence right, {
    required String? leftTimeZoneId,
    required String? rightTimeZoneId,
  }) {
    final leftActiveAt = _activeAt(left, leftTimeZoneId);
    final rightActiveAt = _activeAt(right, rightTimeZoneId);
    final activeComparison = rightActiveAt.compareTo(leftActiveAt);
    return activeComparison != 0
        ? activeComparison
        : left.id.compareTo(right.id);
  }

  AlarmRingingSnapshot _snapshotFor({
    required WakePlan plan,
    required AlarmOccurrence current,
    required List<AlarmOccurrence> occurrences,
    required List<WakePlanOccurrenceException> exceptions,
  }) {
    final sorted = [...occurrences]
      ..sort((left, right) => left.scheduledAt.compareTo(right.scheduledAt));
    final currentIndex = sorted.indexWhere(
      (occurrence) => occurrence.id == current.id,
    );
    final nextScheduled = sorted
        .where(
          (occurrence) =>
              occurrence.status == AlarmOccurrenceStatus.scheduled &&
              occurrence.scheduledAt.compareTo(current.scheduledAt) > 0,
        )
        .firstOrNull;

    return AlarmRingingSnapshot(
      wakePlan: plan,
      currentOccurrence: current,
      occurrenceIndex: currentIndex < 0 ? 1 : currentIndex + 1,
      occurrenceCount: sorted.length,
      nextScheduledAt: nextScheduled?.scheduledAt,
      movedTargetAt: _movedTargetAt(plan, current, exceptions),
    );
  }

  /// The wake target of the moved occurrence that [current] belongs to, if any.
  DateMinute? _movedTargetAt(
    WakePlan plan,
    AlarmOccurrence current,
    List<WakePlanOccurrenceException> exceptions,
  ) {
    if (!exceptions.any((exception) => exception.isMoved)) {
      return null;
    }
    // Scheduling takes natural windows before moved ones, so an alarm they
    // share belongs to the natural one. A window starts at most a day early.
    final replacedDays = {
      for (final exception in exceptions) exception.originalDay,
    };
    final day = current.scheduledAt.day;
    for (final naturalDay in [day, day.addDays(1)]) {
      if (!replacedDays.contains(naturalDay) &&
          plan.occursOnConsideringHolidays(naturalDay, holidays()) &&
          const OccurrencePlanner()
              .wakeInstanceFor(plan, naturalDay)
              .occurrences
              .any((draft) => draft.scheduledAt == current.scheduledAt)) {
        return null;
      }
    }
    for (final exception in exceptions) {
      if (!exception.isMoved) {
        continue;
      }
      final instance = const OccurrencePlanner().wakeInstanceFor(
        plan,
        exception.movedToDay!,
        overrideTargetTime: exception.movedToTargetTime,
      );
      if (instance.occurrences.any(
        (draft) => draft.scheduledAt == current.scheduledAt,
      )) {
        return instance.targetAt;
      }
    }
    return null;
  }
}

class _NativeAlarmState {
  const _NativeAlarmState({required this.ringing, required this.stopped});

  /// Platform alarm ids.
  final Set<String> ringing;
  final Set<String> stopped;
}

abstract class AlarmRingingStore {
  Future<List<WakePlan>> fetchWakePlans({
    required DateTime now,
    bool includeExpiredOneTimeHistory = false,
  });

  Future<AlarmOccurrence?> fetchAlarmOccurrence(String id);

  Future<List<AlarmOccurrenceDismissalIntent>>
  fetchPendingAlarmOccurrenceDismissals();

  Future<AlarmOccurrenceDismissalIntent?> fetchPendingAlarmOccurrenceDismissal(
    String occurrenceId,
  );

  Future<AlarmOccurrenceDismissalPreparation> prepareAlarmOccurrenceDismissal({
    required String occurrenceId,
    required String? expectedPlatformAlarmId,
    required DateTime requestedAt,
  });

  Future<void> completeAlarmOccurrenceDismissal({
    required AlarmOccurrenceDismissalIntent intent,
    required DateTime dismissedAt,
  });

  Future<List<AlarmOccurrence>> fetchOccurrencesForPlan(String wakePlanId);

  Future<List<WakePlanOccurrenceException>> fetchExceptionsForPlan(
    String wakePlanId,
  );
}

class AlarmRingingRepositoryStore implements AlarmRingingStore {
  AlarmRingingRepositoryStore(this._repository);

  final WakePlanRepository _repository;

  @override
  Future<List<WakePlan>> fetchWakePlans({
    required DateTime now,
    bool includeExpiredOneTimeHistory = false,
  }) {
    return _repository.fetchWakePlans(
      now: now,
      includeExpiredOneTimeHistory: includeExpiredOneTimeHistory,
    );
  }

  @override
  Future<AlarmOccurrence?> fetchAlarmOccurrence(String id) {
    return _repository.fetchAlarmOccurrence(id);
  }

  @override
  Future<List<AlarmOccurrenceDismissalIntent>>
  fetchPendingAlarmOccurrenceDismissals() {
    return _repository.fetchPendingAlarmOccurrenceDismissals();
  }

  @override
  Future<AlarmOccurrenceDismissalIntent?> fetchPendingAlarmOccurrenceDismissal(
    String occurrenceId,
  ) {
    return _repository.fetchPendingAlarmOccurrenceDismissal(occurrenceId);
  }

  @override
  Future<AlarmOccurrenceDismissalPreparation> prepareAlarmOccurrenceDismissal({
    required String occurrenceId,
    required String? expectedPlatformAlarmId,
    required DateTime requestedAt,
  }) {
    return _repository.prepareAlarmOccurrenceDismissal(
      occurrenceId: occurrenceId,
      expectedPlatformAlarmId: expectedPlatformAlarmId,
      requestedAt: requestedAt,
    );
  }

  @override
  Future<void> completeAlarmOccurrenceDismissal({
    required AlarmOccurrenceDismissalIntent intent,
    required DateTime dismissedAt,
  }) {
    return _repository.completeAlarmOccurrenceDismissal(
      intent: intent,
      dismissedAt: dismissedAt,
    );
  }

  @override
  Future<List<AlarmOccurrence>> fetchOccurrencesForPlan(String wakePlanId) {
    return _repository.fetchOccurrencesForPlan(wakePlanId);
  }

  @override
  Future<List<WakePlanOccurrenceException>> fetchExceptionsForPlan(
    String wakePlanId,
  ) {
    return _repository.fetchExceptionsForPlan(wakePlanId);
  }
}

class AlarmRingingSnapshot {
  const AlarmRingingSnapshot({
    required this.wakePlan,
    required this.currentOccurrence,
    required this.occurrenceIndex,
    required this.occurrenceCount,
    required this.nextScheduledAt,
    this.movedTargetAt,
  });

  final WakePlan wakePlan;
  final AlarmOccurrence currentOccurrence;
  final int occurrenceIndex;
  final int occurrenceCount;
  final DateMinute? nextScheduledAt;

  /// Set when the current alarm belongs to a moved occurrence. Plan time.
  final DateMinute? movedTargetAt;
}

enum AlarmDismissResult {
  dismissed,
  alreadyDismissed,
  notFound,
  notRinging,
  nativeCancelFailed,
}
