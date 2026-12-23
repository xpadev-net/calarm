import 'dart:async';
import 'dart:developer' as developer;
import 'dart:math';

import '../../../core/platform/device_time_zone.dart';
import '../../../core/platform/native_alarm_gateway.dart';
import '../../../core/time/time.dart';
import '../data/wake_plan_data.dart';
import '../domain/wake_plan_domain.dart';
import 'occurrence_planner.dart';
import 'wake_plan_mutation_coordinator.dart';
import 'wake_plan_scheduling_result.dart';
import 'wake_plan_service_internal_models.dart';
import 'wake_plan_service_store.dart';

export 'wake_plan_mutation_coordinator.dart';
export 'wake_plan_scheduling_result.dart';
export 'wake_plan_service_store.dart';

typedef WakePlanClock = DateTime Function();
typedef HolidaysSnapshot = Set<CalendarDay> Function();

Set<CalendarDay> _noHolidays() => const {};

Future<String?> _noDeviceTimeZoneId() async => null;

class WakePlanService {
  /// A delivered alarm remains actionable for this long. After the window it
  /// is recorded as missed instead of being reactivated as ringing.
  static const Duration nativeEventRingingWindow = Duration(minutes: 15);

  WakePlanService({
    required WakePlanRepository repository,
    required NativeAlarmGateway nativeAlarmGateway,
    OccurrencePlanner occurrencePlanner = const OccurrencePlanner(),
    WakePlanClock? clock,
    HolidaysSnapshot? holidaysSnapshot,
    DeviceTimeZoneId? deviceTimeZoneId,
    int rollingScheduleDays = 7,
    Duration? coverageNoticeLead,
    required WakePlanMutationCoordinator coordinator,
  }) : this._(
         store: WakePlanRepositoryServiceStore(repository),
         coordinator: coordinator,
         nativeAlarmGateway: nativeAlarmGateway,
         occurrencePlanner: occurrencePlanner,
         clock: clock ?? DateTime.now,
         holidaysSnapshot: holidaysSnapshot ?? _noHolidays,
         deviceTimeZoneId: deviceTimeZoneId ?? _noDeviceTimeZoneId,
         rollingScheduleDays: rollingScheduleDays,
         coverageNoticeLead: coverageNoticeLead,
       );

  WakePlanService.withStore({
    required WakePlanServiceStore store,
    required NativeAlarmGateway nativeAlarmGateway,
    OccurrencePlanner occurrencePlanner = const OccurrencePlanner(),
    WakePlanClock? clock,
    HolidaysSnapshot? holidaysSnapshot,
    DeviceTimeZoneId? deviceTimeZoneId,
    int rollingScheduleDays = 7,
    Duration? coverageNoticeLead,
    required WakePlanMutationCoordinator coordinator,
  }) : this._(
         store: store,
         coordinator: coordinator,
         nativeAlarmGateway: nativeAlarmGateway,
         occurrencePlanner: occurrencePlanner,
         clock: clock ?? DateTime.now,
         holidaysSnapshot: holidaysSnapshot ?? _noHolidays,
         deviceTimeZoneId: deviceTimeZoneId ?? _noDeviceTimeZoneId,
         rollingScheduleDays: rollingScheduleDays,
         coverageNoticeLead: coverageNoticeLead,
       );

  WakePlanService._({
    required this._store,
    required this._coordinator,
    required this._nativeAlarmGateway,
    required this._occurrencePlanner,
    required this._clock,
    required this._holidaysSnapshot,
    required this._deviceTimeZoneId,
    required int rollingScheduleDays,
    required this._coverageNoticeLead,
  }) : _rollingScheduleDays = rollingScheduleDays {
    if (rollingScheduleDays <= 0) {
      throw ArgumentError.value(
        rollingScheduleDays,
        'rollingScheduleDays',
        'must be positive',
      );
    }
  }

  final WakePlanServiceStore _store;
  final WakePlanMutationCoordinator _coordinator;
  final NativeAlarmGateway _nativeAlarmGateway;
  final OccurrencePlanner _occurrencePlanner;
  final WakePlanClock _clock;
  final HolidaysSnapshot _holidaysSnapshot;
  final DeviceTimeZoneId _deviceTimeZoneId;
  final int _rollingScheduleDays;

  /// Set where reservations are made far ahead for an app that may stay closed.
  /// The user is then told this long before they run out, and alarms
  /// beyond the OS count limit are left for later instead of failing the plan.
  final Duration? _coverageNoticeLead;

  Future<List<WakePlanSchedulingResult>>? _reconciliation;
  bool _reconciliationPending = false;
  final Map<String, Future<WakePlanSchedulingResult>> _createOperations = {};

  Future<WakePlanSchedulingResult> createPlan(WakePlan plan) {
    final currentOperation = _createOperations[plan.id];
    if (currentOperation != null) {
      return currentOperation;
    }

    final completer = Completer<WakePlanSchedulingResult>();
    final operation = completer.future;
    _createOperations[plan.id] = operation;
    unawaited(_completeCreatePlan(plan: plan, completer: completer));
    return operation;
  }

  Future<void> _completeCreatePlan({
    required WakePlan plan,
    required Completer<WakePlanSchedulingResult> completer,
  }) async {
    try {
      final result = await _mutate(() => _createPlan(plan));
      _createOperations.remove(plan.id);
      completer.complete(result);
    } catch (error, stackTrace) {
      _createOperations.remove(plan.id);
      completer.completeError(error, stackTrace);
    }
  }

  Future<T> _mutate<T>(
    Future<T> Function() operation, {
    bool changesPlans = true,
  }) {
    return _coordinator.run(() async {
      try {
        return await operation();
      } finally {
        await _updateCoverageNotice();
        if (changesPlans) {
          _coordinator.onPlanChanged?.call();
        }
      }
    });
  }

  /// Moves the "open the app" notification to match what is actually reserved.
  Future<void> _updateCoverageNotice() async {
    final lead = _coverageNoticeLead;
    if (lead == null) {
      return;
    }
    try {
      final inventory = await _loadNativeInventory();
      // Without the real reservations, the previous notice is the best guess.
      if (inventory == null || !inventory.isAuthoritative) {
        return;
      }
      final now = _clock();
      final end = await _reservationCoverageEnd(inventory, now);
      var notifyAt = end?.subtract(lead);
      if (end != null && !notifyAt!.isAfter(now)) {
        notifyAt = now.add(end.difference(now) ~/ 2);
      }
      await _nativeAlarmGateway.setCoverageNotice(notifyAt);
    } catch (error) {
      developer.log(
        'WakePlanService: could not update the coverage notice: $error',
        name: 'WakePlanService',
        level: 900,
      );
    }
  }

  /// The earliest point at which an active plan runs out of reservations: its
  /// last reserved alarm before the first one that is missing. Null when every
  /// plan is reserved to its end (one-time and truncated series).
  Future<DateTime?> _reservationCoverageEnd(
    WakePlanNativeInventorySnapshot inventory,
    DateTime now,
  ) async {
    final reservedIds = {
      for (final row in inventory.rows)
        if (row.status == NativeAlarmReservationStatus.scheduled ||
            row.status == NativeAlarmReservationStatus.ringing)
          row.occurrenceId,
    };
    final snapshot = await _store.fetchReconciliationSnapshot(now: now);
    DateTime? earliest;
    for (final plan in snapshot.plans) {
      if (!plan.isEnabled ||
          plan.isDeleted ||
          plan.status == WakePlanStatus.finished) {
        continue;
      }
      final silencedIds = {
        for (final occurrence in await _store.fetchOccurrencesForPlan(plan.id))
          if (occurrence.isUserDisabled ||
              occurrence.status == AlarmOccurrenceStatus.userDisablePending ||
              occurrence.status == AlarmOccurrenceStatus.dismissed ||
              occurrence.status == AlarmOccurrenceStatus.missed)
            occurrence.id,
      };
      final horizon = plan.wallClockAt(now).day.addDays(_rollingScheduleDays);
      final requests =
          (await _buildOccurrenceBundle(plan: plan, now: now)).requests
              .where((request) => !silencedIds.contains(request.occurrenceId))
              .toList()
            ..sort((a, b) => a.scheduledAt.compareTo(b.scheduledAt));
      final repeats = plan.repeatRule.type != RepeatType.oneTime;
      DateTime? lastReserved;
      DateTime? firstMissing;
      for (final request in requests) {
        // A moved alarm far ahead does not cover the days before it.
        if (repeats &&
            lastReserved != null &&
            plan.wallClockAt(request.scheduledAt).day.compareTo(horizon) >= 0) {
          break;
        }
        if (!reservedIds.contains(request.occurrenceId)) {
          firstMissing = request.scheduledAt;
          break;
        }
        lastReserved = request.scheduledAt;
      }
      final until = plan.repeatRule.until;
      final continues =
          repeats && (until == null || until.compareTo(horizon) > 0);
      if (firstMissing == null && !continues) {
        continue;
      }
      // With every alarm in the window switched off, the dates after it still
      // have to be registered by opening the app.
      final end =
          lastReserved ??
          firstMissing ??
          plan.instantOf(
            DateMinute(
              day: horizon,
              time: TimeOfDayMinutes.fromHourMinute(hour: 0, minute: 0),
            ),
          );
      if (earliest == null || end.isBefore(earliest)) {
        earliest = end;
      }
    }
    return earliest;
  }

  bool _isLimitFailure(ScheduleOccurrenceResult result) =>
      _coverageNoticeLead != null &&
      result.failureReason == ScheduleFailureReason.alarmLimit &&
      result.platformAlarmId == null;

  /// Whether everything that can be reserved now was reserved.
  bool _reservedAllThatFits(ScheduleResult result) =>
      result.isSuccess ||
      result.occurrences.isNotEmpty &&
          result.occurrences.every(
            (occurrence) => occurrence.isSuccess || _isLimitFailure(occurrence),
          );

  bool _isLeftOutByLimit(AlarmOccurrence occurrence) =>
      _coverageNoticeLead != null &&
      occurrence.status == AlarmOccurrenceStatus.failed &&
      occurrence.failureReason == alarmLimitFailureReason;

  Future<List<AlarmOccurrence>> fetchOccurrencesForPlan(String wakePlanId) {
    return _coordinator.run(() async {
      final now = _clock();
      final plan = await _store.fetchWakePlan(wakePlanId);
      if (plan == null ||
          !plan.isEnabled ||
          plan.isDeleted ||
          plan.status == WakePlanStatus.finished) {
        return const [];
      }
      final canonicalIds = await _canonicalFutureOccurrenceIds(
        plan: plan,
        now: now,
      );
      final occurrences = await _store.fetchOccurrencesForPlan(wakePlanId);
      return occurrences
          .where((occurrence) => canonicalIds.contains(occurrence.id))
          .toList(growable: false);
    });
  }

  Future<AlarmOccurrenceToggleResult> setOccurrenceEnabled({
    required String wakePlanId,
    required String occurrenceId,
    required bool enabled,
  }) {
    return _mutate(
      () => _setOccurrenceEnabled(
        wakePlanId: wakePlanId,
        occurrenceId: occurrenceId,
        enabled: enabled,
      ),
    );
  }

  Future<AlarmOccurrenceToggleResult> _setOccurrenceEnabled({
    required String wakePlanId,
    required String occurrenceId,
    required bool enabled,
  }) async {
    final now = _clock();
    final occurrences = await _store.fetchOccurrencesForPlan(wakePlanId);
    AlarmOccurrence? occurrence;
    for (final candidate in occurrences) {
      if (candidate.id == occurrenceId) {
        occurrence = candidate;
        break;
      }
    }
    if (occurrence == null || occurrence.wakePlanId != wakePlanId) {
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.invalidState,
        warning: 'The selected alarm occurrence no longer exists.',
      );
    }

    final plan = await _store.fetchWakePlan(wakePlanId);
    if (plan == null ||
        !plan.isEnabled ||
        plan.isDeleted ||
        plan.status == WakePlanStatus.finished) {
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.invalidState,
        occurrence: occurrence,
        warning: 'The wake plan is no longer available for scheduling.',
      );
    }
    final canonicalIds = await _canonicalFutureOccurrenceIds(
      plan: plan,
      now: now,
    );
    if (!canonicalIds.contains(occurrence.id) ||
        !occurrence.isUserToggleEligibleAt(now, timeZoneId: plan.timeZoneId)) {
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.invalidState,
        occurrence: occurrence,
        warning: 'This alarm occurrence can no longer be changed.',
      );
    }

    if (enabled &&
        occurrence.status == AlarmOccurrenceStatus.scheduled &&
        occurrence.hasNativeReservation) {
      return AlarmOccurrenceToggleResult.success(
        status: AlarmOccurrenceToggleStatus.enabled,
        occurrence: occurrence,
      );
    }
    if (!enabled && occurrence.isUserDisabled) {
      return AlarmOccurrenceToggleResult.success(
        status: AlarmOccurrenceToggleStatus.disabled,
        occurrence: occurrence,
      );
    }

    return enabled
        ? _enableOccurrence(plan: plan, occurrence: occurrence, now: now)
        : _disableOccurrence(occurrence: occurrence, now: now);
  }

  Future<AlarmOccurrenceToggleResult> _disableOccurrence({
    required AlarmOccurrence occurrence,
    required DateTime now,
  }) async {
    if (!occurrence.hasNativeReservation) {
      // Nothing to cancel, so turning it off is only a matter of saving it.
      final disabled = occurrence.copyWith(
        status: AlarmOccurrenceStatus.userDisabled,
        failureReason: null,
        updatedAt: now,
      );
      final error = await _trySaveAlarmOccurrences([disabled]);
      return error == null
          ? AlarmOccurrenceToggleResult.success(
              status: AlarmOccurrenceToggleStatus.disabled,
              occurrence: disabled,
            )
          : AlarmOccurrenceToggleResult.failure(
              status: AlarmOccurrenceToggleStatus.recoveryRequired,
              occurrence: occurrence,
              databaseState: WakePlanDatabaseState.unknown,
              persistenceError: error,
              warning: 'The alarm could not be turned off.',
            );
    }
    final pending = occurrence.copyWith(
      status: AlarmOccurrenceStatus.userDisablePending,
      failureReason: null,
      updatedAt: now,
    );
    final pendingPersistenceError = await _trySaveAlarmOccurrences([pending]);
    if (pendingPersistenceError != null) {
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.recoveryRequired,
        occurrence: occurrence,
        databaseState: WakePlanDatabaseState.unknown,
        persistenceError: pendingPersistenceError,
        warning:
            'The off intent could not be saved, so the native alarm was not changed.',
      );
    }

    final cancellationInventory = await _loadNativeInventory();
    final cancelRequest = NativeAlarmCancelRequest(
      occurrenceId: occurrence.id,
      reservationId: _reservationIdForCancellation(
        occurrence: occurrence,
        inventory: cancellationInventory,
      ),
      reservationGeneration: _reservationGenerationForCancellation(
        occurrence: occurrence,
        inventory: cancellationInventory,
      ),
      platformAlarmId: occurrence.platformAlarmId!,
    );
    CancelResult cancelResult;
    try {
      cancelResult = await _nativeAlarmGateway.cancelOccurrences([
        cancelRequest,
      ]);
    } catch (_) {
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.recoveryRequired,
        occurrence: pending,
        databaseState: WakePlanDatabaseState.persisted,
        warning: 'The alarm is still being turned off and will be reconciled.',
      );
    }
    if (!cancelResult.isSuccess) {
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.recoveryRequired,
        occurrence: pending,
        cancelResult: cancelResult,
        databaseState: WakePlanDatabaseState.persisted,
        warning: 'The alarm is still being turned off and will be reconciled.',
      );
    }

    final disabled = pending.copyWith(
      status: AlarmOccurrenceStatus.userDisabled,
      platformAlarmId: null,
      failureReason: null,
      updatedAt: now,
    );
    final persistenceError = await _trySaveAlarmOccurrences([disabled]);
    if (persistenceError == null) {
      return AlarmOccurrenceToggleResult.success(
        status: AlarmOccurrenceToggleStatus.disabled,
        occurrence: disabled,
        cancelResult: cancelResult,
      );
    }
    return AlarmOccurrenceToggleResult.failure(
      status: AlarmOccurrenceToggleStatus.recoveryRequired,
      occurrence: pending,
      cancelResult: cancelResult,
      databaseState: WakePlanDatabaseState.persisted,
      persistenceError: persistenceError,
      warning: 'The disabled state will be completed during reconciliation.',
    );
  }

  Future<AlarmOccurrenceToggleResult> _enableOccurrence({
    required WakePlan plan,
    required AlarmOccurrence occurrence,
    required DateTime now,
  }) async {
    final rearming = occurrence.copyWith(
      status: AlarmOccurrenceStatus.scheduled,
      platformAlarmId: null,
      failureReason: null,
      reservationGeneration: occurrence.reservationGeneration + 1,
      updatedAt: now,
    );
    final requests = await _buildRestorationRequests(
      plan: plan,
      occurrences: [rearming],
      now: now,
    );
    if (requests == null || requests.length != 1) {
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.invalidState,
        occurrence: occurrence,
        warning: 'The alarm occurrence could not be mapped to its wake target.',
      );
    }

    final pending = rearming;
    final pendingPersistenceError = await _trySaveAlarmOccurrences([pending]);
    if (pendingPersistenceError != null) {
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.recoveryRequired,
        occurrence: occurrence,
        databaseState: WakePlanDatabaseState.unknown,
        persistenceError: pendingPersistenceError,
        warning:
            'The alarm could not be enabled because its state was not saved.',
      );
    }

    ScheduleResult scheduleResult;
    try {
      scheduleResult = await _nativeAlarmGateway.scheduleOccurrences(requests);
      if (!scheduleResult.isSuccess) {
        _logScheduleFailure(scheduleResult);
      }
    } catch (error) {
      final request = requests.single;
      final failedResult = ScheduleResult.fromOccurrences([
        ScheduleOccurrenceResult.failure(
          occurrenceId: request.occurrenceId,
          wakePlanId: request.wakePlanId,
          reason: ScheduleFailureReason.nativeError,
          message: error.toString(),
          reservationId: request.reservationId,
          reservationGeneration: request.reservationGeneration,
        ),
      ]);
      _logScheduleFailure(failedResult);
      final uncertain = pending.copyWith(
        status: AlarmOccurrenceStatus.userEnablePending,
        updatedAt: now,
      );
      final persistenceError = await _trySaveAlarmOccurrences([uncertain]);
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.recoveryRequired,
        occurrence: uncertain,
        scheduleResult: failedResult,
        databaseState: persistenceError == null
            ? WakePlanDatabaseState.persisted
            : WakePlanDatabaseState.unknown,
        persistenceError: persistenceError,
        warning:
            'The native scheduling state is unknown and will be reconciled.',
      );
    }
    final completed = _applyScheduleResult(
      occurrences: [pending],
      scheduleResult: scheduleResult,
      updatedAt: now,
    ).single;
    // An alarm the count limit leaves out stays on and is registered later.
    final isLeftOut = _isLeftOutByLimit(completed);
    if (!isLeftOut &&
        !scheduleResult.isSuccess &&
        completed.platformAlarmId == null) {
      final retryableDisabled = occurrence.copyWith(
        reservationGeneration: pending.reservationGeneration,
        updatedAt: now,
      );
      final rollbackPersistenceError = await _trySaveAlarmOccurrences([
        retryableDisabled,
      ]);
      return AlarmOccurrenceToggleResult.failure(
        status: rollbackPersistenceError == null
            ? AlarmOccurrenceToggleStatus.scheduleFailed
            : AlarmOccurrenceToggleStatus.recoveryRequired,
        occurrence: retryableDisabled,
        scheduleResult: scheduleResult,
        databaseState: rollbackPersistenceError == null
            ? WakePlanDatabaseState.persisted
            : WakePlanDatabaseState.unknown,
        persistenceError: rollbackPersistenceError,
        warning: rollbackPersistenceError == null
            ? 'The native alarm could not be turned on.'
            : 'The alarm remains off, but its retry state could not be saved.',
      );
    }
    final completionPersistenceError = await _trySaveAlarmOccurrences([
      completed,
    ]);
    if (completionPersistenceError == null) {
      if (isLeftOut ||
          scheduleResult.isSuccess &&
              completed.status == AlarmOccurrenceStatus.scheduled &&
              completed.hasNativeReservation) {
        return AlarmOccurrenceToggleResult.success(
          status: AlarmOccurrenceToggleStatus.enabled,
          occurrence: completed,
          scheduleResult: scheduleResult,
        );
      }
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.scheduleFailed,
        occurrence: completed,
        scheduleResult: scheduleResult,
        warning: 'The native alarm could not be turned on.',
      );
    }

    final platformAlarmId = completed.platformAlarmId;
    if (platformAlarmId == null) {
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.recoveryRequired,
        occurrence: completed,
        scheduleResult: scheduleResult,
        databaseState: WakePlanDatabaseState.unknown,
        persistenceError: completionPersistenceError,
        warning:
            'The scheduling result could not be saved; recovery is required.',
      );
    }

    CancelResult compensationCancelResult;
    try {
      final compensationInventory = await _loadNativeInventory();
      compensationCancelResult = await _nativeAlarmGateway.cancelOccurrences([
        NativeAlarmCancelRequest(
          occurrenceId: completed.id,
          reservationId: _reservationIdForCancellation(
            occurrence: completed,
            inventory: compensationInventory,
          ),
          reservationGeneration: _reservationGenerationForCancellation(
            occurrence: completed,
            inventory: compensationInventory,
          ),
          platformAlarmId: platformAlarmId,
        ),
      ]);
    } catch (_) {
      final uncertain = completed.copyWith(
        status: AlarmOccurrenceStatus.userEnablePending,
        updatedAt: now,
      );
      final retryPersistenceError = await _trySaveAlarmOccurrences([uncertain]);
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.recoveryRequired,
        occurrence: uncertain,
        scheduleResult: scheduleResult,
        databaseState: retryPersistenceError == null
            ? WakePlanDatabaseState.persisted
            : WakePlanDatabaseState.unknown,
        persistenceError: _firstPersistenceError([
          completionPersistenceError,
          retryPersistenceError,
        ]),
        warning: 'The enabled alarm state is unknown and will be reconciled.',
      );
    }
    if (compensationCancelResult.isSuccess) {
      final rollbackPersistenceError = await _trySaveAlarmOccurrences([
        occurrence.copyWith(
          reservationGeneration: pending.reservationGeneration,
          updatedAt: now,
        ),
      ]);
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.recoveryRequired,
        occurrence: occurrence,
        scheduleResult: scheduleResult,
        compensationCancelResult: compensationCancelResult,
        databaseState: rollbackPersistenceError == null
            ? WakePlanDatabaseState.persisted
            : WakePlanDatabaseState.unknown,
        persistenceError: _firstPersistenceError([
          completionPersistenceError,
          rollbackPersistenceError,
        ]),
        warning: rollbackPersistenceError == null
            ? 'The enabled state could not be saved, so the alarm remains off.'
            : 'The enabled state could not be saved and recovery is required.',
      );
    }

    final uncertain = completed.copyWith(
      status: AlarmOccurrenceStatus.userEnablePending,
      updatedAt: now,
    );
    final retryPersistenceError = await _trySaveAlarmOccurrences([uncertain]);
    if (retryPersistenceError == null) {
      return AlarmOccurrenceToggleResult.failure(
        status: AlarmOccurrenceToggleStatus.recoveryRequired,
        occurrence: uncertain,
        scheduleResult: scheduleResult,
        compensationCancelResult: compensationCancelResult,
        warning: 'The enabled alarm state is unknown and will be reconciled.',
      );
    }
    return AlarmOccurrenceToggleResult.failure(
      status: AlarmOccurrenceToggleStatus.recoveryRequired,
      occurrence: uncertain,
      scheduleResult: scheduleResult,
      compensationCancelResult: compensationCancelResult,
      databaseState: WakePlanDatabaseState.unknown,
      persistenceError: _firstPersistenceError([
        completionPersistenceError,
        retryPersistenceError,
      ]),
      warning: 'The enabled alarm state is unknown and recovery is required.',
    );
  }

  Future<WakePlanNativeInventorySnapshot?> _loadNativeInventory() async {
    NativeAlarmInventoryResult inventory;
    try {
      inventory = await _nativeAlarmGateway.getInventory();
    } catch (_) {
      return null;
    }
    if (!inventory.isSuccess && inventory.rows.isEmpty) {
      return null;
    }
    return WakePlanNativeInventorySnapshot(
      rows: inventory.rows,
      isAuthoritative: inventory.isSuccess,
    );
  }

  WakePlanNativeReservationObservation _observeNativeReservationInInventory({
    required String occurrenceId,
    required String wakePlanId,
    required String reservationId,
    required int reservationGeneration,
    required WakePlanNativeInventorySnapshot? inventory,
  }) {
    if (inventory == null) {
      return const WakePlanNativeReservationObservation.unavailable();
    }
    final exactRowsByPlatformId = <String, NativeAlarmInventoryRow>{};
    final activeRowsByPlatformId = <String, NativeAlarmInventoryRow>{};
    var hasConflictingIdentity = false;
    for (final row in inventory.rows) {
      final isCurrentOccurrence = row.occurrenceId == occurrenceId;
      final isCurrentReservation = row.reservationId == reservationId;
      if (!isCurrentOccurrence && !isCurrentReservation) {
        continue;
      }
      final isLegacyReservationAdoption =
          isCurrentOccurrence &&
          reservationId == occurrenceId &&
          reservationGeneration == 0 &&
          row.reservationGeneration == 0;
      final isExactTuple =
          isCurrentOccurrence &&
          isCurrentReservation &&
          row.reservationGeneration == reservationGeneration;
      if (row.wakePlanId != wakePlanId ||
          (!isExactTuple && !isLegacyReservationAdoption)) {
        hasConflictingIdentity = true;
        continue;
      }
      exactRowsByPlatformId[row.platformAlarmId] = row;
      if (row.status == NativeAlarmReservationStatus.scheduled ||
          row.status == NativeAlarmReservationStatus.ringing) {
        activeRowsByPlatformId[row.platformAlarmId] = row;
      }
    }
    if (hasConflictingIdentity || exactRowsByPlatformId.length > 1) {
      return const WakePlanNativeReservationObservation.ambiguous();
    }
    if (!inventory.isAuthoritative) {
      return const WakePlanNativeReservationObservation.unavailable();
    }
    return WakePlanNativeReservationObservation.authoritative(
      activeRow: activeRowsByPlatformId.values.firstOrNull,
    );
  }

  Future<WakePlanSchedulingResult> _createPlan(WakePlan plan) async {
    final now = _clock();
    // A retry after a partial failure saves the same plan again, possibly after
    // the device has changed zones.
    final existing = await _store.fetchWakePlan(plan.id);
    final persistedPlan = plan.copyWith(
      updatedAt: now,
      timeZoneId: existing == null
          ? plan.timeZoneId ?? await _newPlanTimeZoneId()
          : existing.timeZoneId,
    );
    await _store.saveWakePlan(persistedPlan);
    final existingOccurrences = await _store.fetchOccurrencesForPlan(plan.id);

    return _generateAndSchedule(
      plan: persistedPlan,
      now: now,
      changeState: WakePlanChangeState.committed,
      existingOccurrences: existingOccurrences,
    );
  }

  Future<String?> _newPlanTimeZoneId() async {
    final id = await _deviceTimeZoneId();
    return id != null && isKnownTimeZoneId(id) ? id : null;
  }

  Future<List<WakePlanSchedulingResult>> reconcileSchedules() {
    _reconciliationPending = true;
    final currentReconciliation = _reconciliation;
    if (currentReconciliation != null) {
      return currentReconciliation;
    }

    final completer = Completer<List<WakePlanSchedulingResult>>();
    _reconciliation = completer.future;
    unawaited(_drainReconciliations(completer));
    return completer.future;
  }

  Future<void> _drainReconciliations(
    Completer<List<WakePlanSchedulingResult>> completer,
  ) async {
    var hasError = false;
    Object? lastError;
    StackTrace? lastStackTrace;
    List<WakePlanSchedulingResult> results = const [];

    try {
      do {
        _reconciliationPending = false;
        try {
          results = await _mutate(_runReconciliation, changesPlans: false);
          hasError = false;
        } catch (error, stackTrace) {
          hasError = true;
          lastError = error;
          lastStackTrace = stackTrace;
        }
      } while (_reconciliationPending);

      if (hasError) {
        completer.completeError(lastError!, lastStackTrace!);
      } else {
        completer.complete(results);
      }
    } finally {
      _reconciliation = null;
    }
  }

  Future<List<WakePlanSchedulingResult>> _runReconciliation() async {
    final now = _clock();
    final persistedSnapshot = await _store.fetchReconciliationSnapshot(
      now: now,
    );
    final inventory = await _loadNativeInventory();
    final eventReconciliation = await _reconcileNativeAlarmEvents(
      snapshot: persistedSnapshot,
      inventory: inventory,
      now: now,
    );
    final plans = persistedSnapshot.plans;
    final inventoryPreparation = await _prepareWholeInventory(
      plans: plans,
      occurrences: eventReconciliation.occurrences,
      unacknowledgedEventPlatformAlarmIds:
          eventReconciliation.unacknowledgedPlatformAlarmIds,
      corruptPlanIds: persistedSnapshot.corruptPlanIds,
      corruptOccurrenceIds: persistedSnapshot.corruptOccurrenceIds,
      corruptOccurrenceWakePlanIds:
          persistedSnapshot.corruptOccurrenceWakePlanIds,
      inventory: inventory,
      now: now,
    );
    final decodedPlanIds = plans.map((plan) => plan.id).toSet();
    final results = <WakePlanSchedulingResult>[
      for (final planId in inventoryPreparation.blockedPlanIds)
        if (!decodedPlanIds.contains(planId))
          _inventoryRecoveryResultForPlanId(
            wakePlanId: planId,
            occurrences:
                inventoryPreparation.occurrencesByPlan[planId] ?? const [],
            persistenceError:
                inventoryPreparation.persistenceErrorsByPlan[planId],
          ),
    ];

    for (final plan in plans) {
      final persistedOccurrences =
          inventoryPreparation.occurrencesByPlan[plan.id] ?? const [];
      if (!plan.isEnabled ||
          plan.isDeleted ||
          plan.status == WakePlanStatus.finished) {
        if (inventoryPreparation.blockedPlanIds.contains(plan.id)) {
          results.add(
            _inventoryRecoveryResult(
              plan: plan,
              occurrences: persistedOccurrences,
            ),
          );
        }
        continue;
      }
      if (inventoryPreparation.blockedPlanIds.contains(plan.id)) {
        results.add(
          _inventoryRecoveryResult(
            plan: plan,
            occurrences: persistedOccurrences,
            persistenceError:
                inventoryPreparation.persistenceErrorsByPlan[plan.id],
          ),
        );
        continue;
      }

      try {
        WakePlanSchedulingResult result;
        if (plan.repeatRule.type == RepeatType.weekly ||
            inventoryPreparation.scheduleCanonicalPlanIds.contains(plan.id)) {
          result = await _reconcilePlan(
            plan: plan,
            now: now,
            persistedOccurrences: persistedOccurrences,
            inventory: inventoryPreparation.inventory,
          );
        } else {
          final recoveryOccurrenceIds = await _oneTimeRecoveryOccurrenceIds(
            plan: plan,
            now: now,
            persistedOccurrences: persistedOccurrences,
          );
          if (recoveryOccurrenceIds.isEmpty) {
            if (inventoryPreparation.recoveryPlanIds.contains(plan.id)) {
              results.add(
                _inventoryRecoveryResult(
                  plan: plan,
                  occurrences: persistedOccurrences,
                  persistenceError:
                      inventoryPreparation.persistenceErrorsByPlan[plan.id],
                ),
              );
            } else if (inventoryPreparation.repairedPlanIds.contains(plan.id)) {
              results.add(
                _successfulReconciliationResult(
                  plan: plan,
                  occurrences: persistedOccurrences,
                ),
              );
            }
            continue;
          }
          result = await _reconcilePlan(
            plan: plan,
            now: now,
            persistedOccurrences: persistedOccurrences,
            scheduleCandidateIds: recoveryOccurrenceIds,
            inventory: inventoryPreparation.inventory,
          );
        }
        results.add(
          inventoryPreparation.recoveryPlanIds.contains(plan.id)
              ? _withInventoryRecovery(
                  result,
                  inventoryPreparation.persistenceErrorsByPlan[plan.id],
                )
              : result,
        );
      } catch (error) {
        results.add(
          _inventoryRecoveryResult(
            plan: plan,
            occurrences: persistedOccurrences,
            persistenceError: 'Wake plan reconciliation failed: $error',
          ),
        );
      }
    }

    await _pruneOccurrenceHistory(
      inventory: inventoryPreparation.inventory,
      pendingEventPlatformAlarmIds: eventReconciliation.pendingPlatformAlarmIds,
      corruptWakePlanIds: {
        ...persistedSnapshot.corruptPlanIds,
        ...persistedSnapshot.corruptOccurrenceWakePlanIds,
      },
      now: now,
    );

    return results;
  }

  /// Keeps the occurrence history, which every save reads, from growing without
  /// bound. Without the whole inventory it is unknown what may still ring, so
  /// nothing is removed.
  Future<void> _pruneOccurrenceHistory({
    required WakePlanNativeInventorySnapshot? inventory,
    required Set<String> pendingEventPlatformAlarmIds,
    required Set<String> corruptWakePlanIds,
    required DateTime now,
  }) async {
    if (inventory == null || !inventory.isAuthoritative) {
      return;
    }
    try {
      await _store.pruneOccurrenceHistory(
        now: now,
        keepOccurrenceIds: {for (final row in inventory.rows) row.occurrenceId},
        keepReservationIds: {
          for (final row in inventory.rows) row.reservationId,
        },
        keepPlatformAlarmIds: {
          for (final row in inventory.rows) row.platformAlarmId,
          ...pendingEventPlatformAlarmIds,
        },
        keepWakePlanIds: corruptWakePlanIds,
      );
    } catch (error) {
      // The next reconciliation tries again.
      developer.log(
        'WakePlanService: could not prune occurrence history: $error',
        name: 'WakePlanService',
        level: 900,
      );
    }
  }

  Future<
    ({
      List<AlarmOccurrence> occurrences,
      Set<String> unacknowledgedPlatformAlarmIds,
      Set<String> pendingPlatformAlarmIds,
    })
  >
  _reconcileNativeAlarmEvents({
    required WakePlanReconciliationSnapshot snapshot,
    required WakePlanNativeInventorySnapshot? inventory,
    required DateTime now,
  }) async {
    List<NativeAlarmEvent> events;
    try {
      events = await _nativeAlarmGateway.fetchAlarmEvents();
    } catch (_) {
      events = const [];
    }

    final eventIds = events.map((event) => event.eventId).toSet();
    final batchIsValid =
        eventIds.length == events.length &&
        events.every(
          (event) =>
              event.eventId.trim().isNotEmpty &&
              event.platformAlarmId.trim().isNotEmpty &&
              event.timestamp.millisecondsSinceEpoch >= 0,
        );
    if (!batchIsValid) {
      events = const [];
    } else {
      events = [...events]
        ..sort((left, right) {
          final timestampComparison = left.timestamp.compareTo(right.timestamp);
          return timestampComparison != 0
              ? timestampComparison
              : left.eventId.compareTo(right.eventId);
        });
    }

    final snapshotOccurrenceIds = snapshot.occurrences
        .map((occurrence) => occurrence.id)
        .toSet();
    final eventMatches = events.isEmpty
        ? AlarmOccurrencePlatformMatchSnapshot(
            occurrences: const [],
            corruptPlatformAlarmIds: const {},
          )
        : await _store.fetchAlarmOccurrencesByPlatformAlarmIds(
            events.map((event) => event.platformAlarmId).toSet(),
          );
    final occurrencesById = <String, AlarmOccurrence>{
      for (final occurrence in snapshot.occurrences) occurrence.id: occurrence,
      for (final occurrence in eventMatches.occurrences)
        occurrence.id: occurrence,
    };
    final snapshotPlanIds = snapshot.plans.map((plan) => plan.id).toSet();
    // A one-time plan can become history, and leave the snapshot, while its
    // alarm still rings.
    final ringingHistoryPlans = [
      for (final planId in {
        for (final row in inventory?.rows ?? const <NativeAlarmInventoryRow>[])
          if (row.status == NativeAlarmReservationStatus.ringing &&
              !snapshotPlanIds.contains(row.wakePlanId) &&
              !snapshot.corruptPlanIds.contains(row.wakePlanId))
            row.wakePlanId,
      })
        await _store.fetchWakePlan(planId),
    ].whereType<WakePlan>();
    final activePlanIds = [...snapshot.plans, ...ringingHistoryPlans]
        .where(
          (plan) =>
              plan.isEnabled &&
              !plan.isDeleted &&
              plan.status != WakePlanStatus.finished,
        )
        .map((plan) => plan.id)
        .toSet();
    final occurrenceIdsByPlatformId = <String, Set<String>>{};
    for (final occurrence in occurrencesById.values) {
      final platformAlarmId = occurrence.platformAlarmId;
      if (platformAlarmId != null) {
        (occurrenceIdsByPlatformId[platformAlarmId] ??= {}).add(occurrence.id);
      }
    }

    // An alarm the platform still rings has not been missed, however late.
    final ringingPlatformAlarmIds = {
      for (final row in inventory?.rows ?? const <NativeAlarmInventoryRow>[])
        if (row.status == NativeAlarmReservationStatus.ringing)
          row.platformAlarmId,
    };
    final acknowledgedEventIds = <String>[];
    final changedOccurrenceIds = <String>{};
    for (final event in events) {
      final matchingIds = occurrenceIdsByPlatformId[event.platformAlarmId];
      if (eventMatches.corruptPlatformAlarmIds.contains(
            event.platformAlarmId,
          ) ||
          matchingIds == null ||
          matchingIds.length != 1) {
        continue;
      }
      final occurrenceId = matchingIds.single;
      final occurrence = occurrencesById[occurrenceId]!;
      if (snapshot.corruptOccurrenceIds.contains(occurrence.id) ||
          snapshot.corruptPlanIds.contains(occurrence.wakePlanId) ||
          snapshot.corruptOccurrenceWakePlanIds.contains(
            occurrence.wakePlanId,
          ) ||
          !_inventoryAllowsNativeEvent(
            occurrence: occurrence,
            occurrencesById: occurrencesById,
            inventory: inventory,
          )) {
        continue;
      }

      final applied = _applyNativeAlarmEvent(
        occurrence: occurrence,
        event: event,
        now: now,
        mayRing: activePlanIds.contains(occurrence.wakePlanId),
        isRinging: ringingPlatformAlarmIds.contains(event.platformAlarmId),
      );
      if (applied == null) {
        continue;
      }
      occurrencesById[occurrenceId] = applied;
      acknowledgedEventIds.add(event.eventId);
      if (applied != occurrence) {
        changedOccurrenceIds.add(occurrenceId);
      }
    }

    for (final entry in occurrencesById.entries.toList(growable: false)) {
      final occurrence = entry.value;
      final firedAt = occurrence.firedAt;
      final isCorrupt =
          snapshot.corruptOccurrenceIds.contains(occurrence.id) ||
          snapshot.corruptPlanIds.contains(occurrence.wakePlanId) ||
          snapshot.corruptOccurrenceWakePlanIds.contains(occurrence.wakePlanId);
      // Without the whole inventory it is unknown whether it still rings.
      if (!isCorrupt &&
          inventory?.isAuthoritative == true &&
          occurrence.status == AlarmOccurrenceStatus.ringing &&
          !ringingPlatformAlarmIds.contains(occurrence.platformAlarmId) &&
          firedAt != null &&
          firedAt.isBefore(now.subtract(nativeEventRingingWindow))) {
        occurrencesById[entry.key] = occurrence.copyWith(
          status: AlarmOccurrenceStatus.missed,
          updatedAt: now,
        );
        changedOccurrenceIds.add(entry.key);
      }
    }

    if (changedOccurrenceIds.isNotEmpty) {
      await _store.saveAlarmOccurrences(
        changedOccurrenceIds.map((id) => occurrencesById[id]!),
      );
    }
    final unacknowledgedPlatformAlarmIds = <String>{};
    if (acknowledgedEventIds.isNotEmpty) {
      try {
        await _nativeAlarmGateway.acknowledgeAlarmEvents(acknowledgedEventIds);
      } catch (_) {
        // The journal remains durable. Replaying the already-persisted state
        // is idempotent because terminal rows retain their platform identity.
        final acknowledgedIds = acknowledgedEventIds.toSet();
        unacknowledgedPlatformAlarmIds.addAll(
          events
              .where((event) => acknowledgedIds.contains(event.eventId))
              .map((event) => event.platformAlarmId),
        );
      }
    }
    return (
      occurrences: snapshotOccurrenceIds
          .map((id) => occurrencesById[id]!)
          .toList(growable: false),
      unacknowledgedPlatformAlarmIds: unacknowledgedPlatformAlarmIds,
      // Events the platform will deliver again still need their rows.
      pendingPlatformAlarmIds: {
        ...unacknowledgedPlatformAlarmIds,
        for (final event in events)
          if (!acknowledgedEventIds.contains(event.eventId))
            event.platformAlarmId,
      },
    );
  }

  bool _inventoryAllowsNativeEvent({
    required AlarmOccurrence occurrence,
    required Map<String, AlarmOccurrence> occurrencesById,
    required WakePlanNativeInventorySnapshot? inventory,
  }) {
    if (inventory == null) {
      return false;
    }
    if (!inventory.isAuthoritative) {
      return false;
    }
    for (final row in inventory.rows) {
      final touchesOccurrence =
          row.reservationId == occurrence.reservationId ||
          row.occurrenceId == occurrence.id ||
          row.platformAlarmId == occurrence.platformAlarmId;
      if (touchesOccurrence &&
          (row.reservationId != occurrence.reservationId ||
              row.reservationGeneration != occurrence.reservationGeneration ||
              row.occurrenceId != occurrence.id ||
              row.wakePlanId != occurrence.wakePlanId ||
              row.platformAlarmId != occurrence.platformAlarmId)) {
        return false;
      }
      if (row.wakePlanId == occurrence.wakePlanId) {
        final byReservation = occurrencesById.values
            .where(
              (candidate) =>
                  candidate.reservationId == row.reservationId &&
                  candidate.reservationGeneration == row.reservationGeneration,
            )
            .toList(growable: false);
        final byOccurrence = occurrencesById[row.occurrenceId];
        if ((byReservation.length > 1 ||
                (byReservation.isNotEmpty &&
                    (byReservation.single.wakePlanId != row.wakePlanId ||
                        byReservation.single.id != row.occurrenceId))) ||
            (byOccurrence != null &&
                byOccurrence.wakePlanId != row.wakePlanId)) {
          return false;
        }
      }
    }
    return true;
  }

  AlarmOccurrence? _applyNativeAlarmEvent({
    required AlarmOccurrence occurrence,
    required NativeAlarmEvent event,
    required DateTime now,
    required bool mayRing,
    required bool isRinging,
  }) {
    if (event.timestamp.isAfter(now)) {
      return null;
    }
    switch (event.type) {
      case NativeAlarmEventType.delivered:
        switch (occurrence.status) {
          case AlarmOccurrenceStatus.scheduled:
            final isStillCurrent =
                mayRing &&
                (isRinging ||
                    !event.timestamp.isBefore(
                      now.subtract(nativeEventRingingWindow),
                    ));
            return occurrence.copyWith(
              status: isStillCurrent
                  ? AlarmOccurrenceStatus.ringing
                  : AlarmOccurrenceStatus.missed,
              firedAt: occurrence.firedAt ?? event.timestamp,
              updatedAt: now,
            );
          case AlarmOccurrenceStatus.ringing:
            final firedAt = occurrence.firedAt!;
            if (isRinging ||
                !firedAt.isBefore(now.subtract(nativeEventRingingWindow))) {
              return occurrence;
            }
            return occurrence.copyWith(
              status: AlarmOccurrenceStatus.missed,
              updatedAt: now,
            );
          case AlarmOccurrenceStatus.dismissed:
          case AlarmOccurrenceStatus.missed:
            return occurrence;
          case AlarmOccurrenceStatus.userDisabled:
          case AlarmOccurrenceStatus.userDisablePending:
          case AlarmOccurrenceStatus.userEnablePending:
          case AlarmOccurrenceStatus.expired:
          case AlarmOccurrenceStatus.cancelled:
          case AlarmOccurrenceStatus.failed:
          case AlarmOccurrenceStatus.unknownPersisted:
            return null;
        }
      case NativeAlarmEventType.dismissed:
        switch (occurrence.status) {
          case AlarmOccurrenceStatus.scheduled:
          case AlarmOccurrenceStatus.ringing:
          case AlarmOccurrenceStatus.missed:
            final firedAt = occurrence.firedAt ?? event.timestamp;
            return occurrence.copyWith(
              status: AlarmOccurrenceStatus.dismissed,
              firedAt: firedAt,
              dismissedAt: event.timestamp.isBefore(firedAt)
                  ? firedAt
                  : event.timestamp,
              updatedAt: now,
            );
          case AlarmOccurrenceStatus.dismissed:
            return occurrence;
          case AlarmOccurrenceStatus.userDisabled:
          case AlarmOccurrenceStatus.userDisablePending:
          case AlarmOccurrenceStatus.userEnablePending:
          case AlarmOccurrenceStatus.expired:
          case AlarmOccurrenceStatus.cancelled:
          case AlarmOccurrenceStatus.failed:
          case AlarmOccurrenceStatus.unknownPersisted:
            return null;
        }
    }
  }

  Future<WakePlanWholeInventoryPreparation> _prepareWholeInventory({
    required List<WakePlan> plans,
    required List<AlarmOccurrence> occurrences,
    required Set<String> unacknowledgedEventPlatformAlarmIds,
    required Set<String> corruptPlanIds,
    required Set<String> corruptOccurrenceIds,
    required Set<String> corruptOccurrenceWakePlanIds,
    required WakePlanNativeInventorySnapshot? inventory,
    required DateTime now,
  }) async {
    // The caller's set is unmodifiable; duplicate identities found below have
    // to block only the affected plans instead of failing every plan.
    corruptOccurrenceWakePlanIds = Set.of(corruptOccurrenceWakePlanIds);
    final originalById = {
      for (final occurrence in occurrences) occurrence.id: occurrence,
    };
    final originalByReservation = <String, AlarmOccurrence>{};
    for (final occurrence in occurrences) {
      final prior = originalByReservation[occurrence.reservationId];
      if (prior == null ||
          prior.reservationGeneration < occurrence.reservationGeneration) {
        originalByReservation[occurrence.reservationId] = occurrence;
      } else if (prior.reservationGeneration ==
              occurrence.reservationGeneration &&
          prior.id != occurrence.id) {
        corruptOccurrenceWakePlanIds
          ..add(prior.wakePlanId)
          ..add(occurrence.wakePlanId);
      }
    }
    final plansById = {for (final plan in plans) plan.id: plan};
    final knownPlanIds = plans.map((plan) => plan.id).toSet();
    final activePlanIds = plans
        .where(
          (plan) =>
              plan.isEnabled &&
              !plan.isDeleted &&
              plan.status != WakePlanStatus.finished,
        )
        .map((plan) => plan.id)
        .toSet();
    final corruptInventoryPlanIds = <String>{
      ...corruptPlanIds,
      ...corruptOccurrenceWakePlanIds,
    };
    final desiredById = <String, AlarmOccurrence>{};
    final desiredPlanIdsById = <String, Set<String>>{};
    final exceptionsByPlanId = <String, List<WakePlanOccurrenceException>>{};
    for (final plan in plans) {
      if (!activePlanIds.contains(plan.id)) {
        continue;
      }
      final bundle = await _buildOccurrenceBundle(plan: plan, now: now);
      exceptionsByPlanId[plan.id] = bundle.exceptions;
      for (final occurrence in bundle.occurrences) {
        desiredById[occurrence.id] = occurrence;
        (desiredPlanIdsById[occurrence.id] ??= {}).add(plan.id);
      }
    }
    for (final planIds in desiredPlanIdsById.values) {
      if (planIds.length > 1) {
        corruptInventoryPlanIds.addAll(planIds);
      }
    }
    final plansWithDesiredOccurrences = desiredById.values
        .map((occurrence) => occurrence.wakePlanId)
        .toSet();
    final plansAwaitingAuthoritativeRetirement = <String>{};
    for (final occurrence in occurrences) {
      final mayRetainNativeReservation =
          occurrence.hasNativeReservation ||
          switch (occurrence.status) {
            AlarmOccurrenceStatus.ringing ||
            AlarmOccurrenceStatus.userDisablePending ||
            AlarmOccurrenceStatus.userEnablePending ||
            AlarmOccurrenceStatus.unknownPersisted => true,
            _ => false,
          };
      final owningPlan = plansById[occurrence.wakePlanId];
      final isFuture = instantInZone(
        occurrence.scheduledAt,
        owningPlan?.timeZoneId,
      ).isAfter(now);
      final hasPastEditRetirementSignature =
          owningPlan != null &&
          _hasPastEditRetirementSignature(
            occurrence: occurrence,
            plan: owningPlan,
            exceptions: exceptionsByPlanId[occurrence.wakePlanId] ?? const [],
          );
      if (activePlanIds.contains(occurrence.wakePlanId) &&
          (isFuture || hasPastEditRetirementSignature) &&
          desiredById[occurrence.id]?.wakePlanId != occurrence.wakePlanId &&
          mayRetainNativeReservation) {
        plansAwaitingAuthoritativeRetirement.add(occurrence.wakePlanId);
      }
    }
    for (final corruptOccurrenceId in corruptOccurrenceIds) {
      final decoded = originalById[corruptOccurrenceId];
      if (decoded != null) {
        corruptInventoryPlanIds.add(decoded.wakePlanId);
      }
      corruptInventoryPlanIds.addAll(
        desiredPlanIdsById[corruptOccurrenceId] ?? const {},
      );
    }
    Set<String> participantPlanIds(NativeAlarmInventoryRow row) {
      final participants = <String>{row.wakePlanId};
      for (final identity in {row.reservationId, row.occurrenceId}) {
        final decoded = originalById[identity];
        if (decoded != null) {
          participants.add(decoded.wakePlanId);
        }
        participants.addAll(desiredPlanIdsById[identity] ?? const {});
      }
      final reservationOwner = originalByReservation[row.reservationId];
      if (reservationOwner != null) {
        participants.add(reservationOwner.wakePlanId);
      }
      return participants;
    }

    bool hasOwnedParticipant(Set<String> participants) {
      return participants.any(
        (planId) =>
            knownPlanIds.contains(planId) || corruptPlanIds.contains(planId),
      );
    }

    bool isActiveInventoryRow(NativeAlarmInventoryRow row) {
      return row.status == NativeAlarmReservationStatus.scheduled ||
          row.status == NativeAlarmReservationStatus.ringing;
    }

    final activeReservationCounts = <String, int>{};
    final activeOccurrenceCounts = <String, int>{};
    for (final row in inventory?.rows ?? const <NativeAlarmInventoryRow>[]) {
      if (!isActiveInventoryRow(row)) {
        continue;
      }
      activeReservationCounts.update(
        row.reservationId,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      activeOccurrenceCounts.update(
        row.occurrenceId,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
    }

    bool hasTupleConflict(NativeAlarmInventoryRow row) {
      final byReservation = originalByReservation[row.reservationId];
      final byOccurrence = originalById[row.occurrenceId];
      final isKnownSamePlanOccurrence =
          byOccurrence?.wakePlanId == row.wakePlanId ||
          (desiredPlanIdsById[row.occurrenceId]?.contains(row.wakePlanId) ??
              false);
      return (isActiveInventoryRow(row) &&
              ((activeReservationCounts[row.reservationId] ?? 0) > 1 ||
                  (activeOccurrenceCounts[row.occurrenceId] ?? 0) > 1)) ||
          participantPlanIds(row).length > 1 ||
          (byReservation != null &&
              (byReservation.wakePlanId != row.wakePlanId ||
                  row.reservationGeneration <
                      byReservation.reservationGeneration ||
                  (row.reservationGeneration ==
                          byReservation.reservationGeneration &&
                      byReservation.id != row.occurrenceId) ||
                  (byReservation.id != row.occurrenceId &&
                      !isKnownSamePlanOccurrence))) ||
          (byOccurrence != null &&
              (byOccurrence.wakePlanId != row.wakePlanId ||
                  (byOccurrence.reservationId != row.reservationId &&
                      !(byOccurrence.reservationId == byOccurrence.id &&
                          byOccurrence.reservationGeneration == 0 &&
                          row.reservationGeneration == 0)) ||
                  row.reservationGeneration <
                      byOccurrence.reservationGeneration));
    }

    void propagateBlockedParticipants() {
      if (inventory == null) {
        return;
      }
      var expanded = true;
      while (expanded) {
        expanded = false;
        for (final row in inventory.rows) {
          final participants = participantPlanIds(row);
          if (!participants.any(corruptInventoryPlanIds.contains)) {
            continue;
          }
          final previousLength = corruptInventoryPlanIds.length;
          corruptInventoryPlanIds.addAll(participants);
          expanded =
              expanded || corruptInventoryPlanIds.length != previousLength;
        }
      }
    }

    if (inventory != null) {
      for (final row in inventory.rows) {
        final participants = participantPlanIds(row);
        if (corruptOccurrenceIds.contains(row.reservationId) ||
            corruptOccurrenceIds.contains(row.occurrenceId)) {
          corruptInventoryPlanIds.addAll(participants);
        }
        if (hasTupleConflict(row) && hasOwnedParticipant(participants)) {
          corruptInventoryPlanIds.addAll(participants);
        }
      }
    }
    propagateBlockedParticipants();
    // An edited plan must not schedule replacement identities until native
    // authority proves its persisted old identities have been retired.
    Set<String> nonAuthoritativeBlockedPlanIds() => {
      ...corruptInventoryPlanIds,
      ...plansAwaitingAuthoritativeRetirement,
    };
    if (inventory == null || !inventory.isAuthoritative) {
      return WakePlanWholeInventoryPreparation(
        inventory: inventory,
        occurrences: occurrences,
        recoveryPlanIds: {...activePlanIds, ...corruptInventoryPlanIds},
        blockedPlanIds: nonAuthoritativeBlockedPlanIds(),
      );
    }

    var hasConflictingIdentity = false;
    for (final row in inventory.rows) {
      final participants = participantPlanIds(row);
      if (hasTupleConflict(row)) {
        hasConflictingIdentity = true;
        if (hasOwnedParticipant(participants)) {
          corruptInventoryPlanIds.addAll(participants);
        }
      }
    }
    propagateBlockedParticipants();
    if (hasConflictingIdentity) {
      return WakePlanWholeInventoryPreparation(
        inventory: WakePlanNativeInventorySnapshot(
          rows: inventory.rows,
          isAuthoritative: false,
        ),
        occurrences: occurrences,
        recoveryPlanIds: {...activePlanIds, ...corruptInventoryPlanIds},
        blockedPlanIds: nonAuthoritativeBlockedPlanIds(),
      );
    }

    final activeRowsByOccurrence = <String, NativeAlarmInventoryRow>{};
    for (final row in inventory.rows) {
      final participants = participantPlanIds(row);
      final isActive = isActiveInventoryRow(row);
      if (!isActive && hasOwnedParticipant(participants)) {
        corruptInventoryPlanIds.addAll(participants);
        continue;
      }
      if (participants.any(corruptInventoryPlanIds.contains)) {
        corruptInventoryPlanIds.addAll(participants);
        continue;
      }
      if (isActive) {
        activeRowsByOccurrence[row.occurrenceId] = row;
      }
    }
    propagateBlockedParticipants();

    final reconciledById = Map<String, AlarmOccurrence>.of(originalById);
    final changed = <AlarmOccurrence>[];
    final ownedNativeOnly = <NativeAlarmInventoryRow>[];
    final decodedOrphanIds = <String>{};
    final scheduleCanonicalPlanIds = <String>{};
    final recoveryPlanIds = <String>{...corruptInventoryPlanIds};
    final repairedPlanIds = <String>{};
    final blockedPlanIds = <String>{...corruptInventoryPlanIds};
    final persistenceErrorsByPlan = <String, String>{};

    for (final occurrence in occurrences) {
      if (corruptInventoryPlanIds.contains(occurrence.wakePlanId)) {
        continue;
      }
      final row = activeRowsByOccurrence.remove(occurrence.id);
      final owningPlan = plansById[occurrence.wakePlanId];
      final isFuture = instantInZone(
        occurrence.scheduledAt,
        owningPlan?.timeZoneId,
      ).isAfter(now);
      final isActivePlan = activePlanIds.contains(occurrence.wakePlanId);
      final isCanonicalDesired =
          desiredById[occurrence.id]?.wakePlanId == occurrence.wakePlanId;
      AlarmOccurrence reconciled = occurrence;
      final hasPastEditRetirementSignature =
          !isFuture &&
          !isCanonicalDesired &&
          owningPlan != null &&
          _hasPastEditRetirementSignature(
            occurrence: occurrence,
            plan: owningPlan,
            exceptions: exceptionsByPlanId[occurrence.wakePlanId] ?? const [],
          );
      if (!isFuture && !hasPastEditRetirementSignature) {
        continue;
      }
      if (!isActivePlan) {
        if (row != null) {
          ownedNativeOnly.add(row);
        }
        continue;
      }
      if (!isCanonicalDesired) {
        if (row != null) {
          scheduleCanonicalPlanIds.add(occurrence.wakePlanId);
          ownedNativeOnly.add(row);
          decodedOrphanIds.add(occurrence.id);
          continue;
        }
        final needsCanonicalRecovery = switch (occurrence.status) {
          AlarmOccurrenceStatus.scheduled ||
          AlarmOccurrenceStatus.ringing ||
          AlarmOccurrenceStatus.userDisablePending ||
          AlarmOccurrenceStatus.userEnablePending ||
          AlarmOccurrenceStatus.unknownPersisted => true,
          AlarmOccurrenceStatus.dismissed || AlarmOccurrenceStatus.missed =>
            plansWithDesiredOccurrences.contains(occurrence.wakePlanId),
          _ => false,
        };
        if (!needsCanonicalRecovery) {
          continue;
        }
        scheduleCanonicalPlanIds.add(occurrence.wakePlanId);
        if (occurrence.platformAlarmId case final platformAlarmId?
            when unacknowledgedEventPlatformAlarmIds.contains(
              platformAlarmId,
            )) {
          continue;
        }
        reconciled = switch (occurrence.status) {
          AlarmOccurrenceStatus.dismissed ||
          AlarmOccurrenceStatus.missed => occurrence.copyWith(
            platformAlarmId: null,
            failureReason: null,
            updatedAt: now,
          ),
          _ => occurrence.copyWith(
            status: AlarmOccurrenceStatus.cancelled,
            platformAlarmId: null,
            firedAt: null,
            dismissedAt: null,
            failureReason: null,
            updatedAt: now,
          ),
        };
        reconciledById[occurrence.id] = reconciled;
        changed.add(reconciled);
        repairedPlanIds.add(occurrence.wakePlanId);
        continue;
      }
      if (row != null) {
        final expectsReservation = switch (occurrence.status) {
          AlarmOccurrenceStatus.scheduled ||
          AlarmOccurrenceStatus.ringing ||
          AlarmOccurrenceStatus.userDisablePending ||
          AlarmOccurrenceStatus.userEnablePending ||
          AlarmOccurrenceStatus.unknownPersisted => true,
          AlarmOccurrenceStatus.cancelled ||
          AlarmOccurrenceStatus.failed => true,
          _ => false,
        };
        if (!expectsReservation) {
          ownedNativeOnly.add(row);
          continue;
        }
        reconciled = switch (occurrence.status) {
          AlarmOccurrenceStatus.userEnablePending => occurrence.copyWith(
            status: AlarmOccurrenceStatus.scheduled,
            platformAlarmId: row.platformAlarmId,
            reservationId: row.reservationId,
            reservationGeneration: row.reservationGeneration,
            failureReason: null,
            updatedAt: now,
          ),
          AlarmOccurrenceStatus.cancelled ||
          AlarmOccurrenceStatus.failed => occurrence.copyWith(
            status: AlarmOccurrenceStatus.scheduled,
            platformAlarmId: row.platformAlarmId,
            reservationId: row.reservationId,
            reservationGeneration: row.reservationGeneration,
            failureReason: null,
            updatedAt: now,
          ),
          _ => occurrence.copyWith(
            platformAlarmId: row.platformAlarmId,
            reservationId: row.reservationId,
            reservationGeneration: row.reservationGeneration,
            updatedAt: now,
          ),
        };
      } else {
        reconciled = switch (occurrence.status) {
          AlarmOccurrenceStatus.scheduled => occurrence.copyWith(
            platformAlarmId: null,
            failureReason: null,
            // iOS retires the generation of an alarm it no longer holds, so
            // registering a future one again needs the next generation.
            reservationGeneration:
                occurrence.platformAlarmId != null &&
                    instantInZone(
                      occurrence.scheduledAt,
                      owningPlan?.timeZoneId,
                    ).isAfter(now)
                ? occurrence.reservationGeneration + 1
                : occurrence.reservationGeneration,
            updatedAt: now,
          ),
          AlarmOccurrenceStatus.userEnablePending => occurrence.copyWith(
            status: AlarmOccurrenceStatus.scheduled,
            platformAlarmId: null,
            reservationGeneration: occurrence.reservationGeneration + 1,
            failureReason: null,
            updatedAt: now,
          ),
          AlarmOccurrenceStatus.userDisablePending => occurrence.copyWith(
            status: AlarmOccurrenceStatus.userDisabled,
            platformAlarmId: null,
            failureReason: null,
            updatedAt: now,
          ),
          AlarmOccurrenceStatus.unknownPersisted => occurrence.copyWith(
            platformAlarmId: null,
            updatedAt: now,
          ),
          AlarmOccurrenceStatus.ringing => occurrence,
          _ => occurrence,
        };
      }
      if (reconciled.status != occurrence.status ||
          reconciled.platformAlarmId != occurrence.platformAlarmId ||
          reconciled.reservationId != occurrence.reservationId ||
          reconciled.reservationGeneration !=
              occurrence.reservationGeneration) {
        reconciledById[occurrence.id] = reconciled;
        changed.add(reconciled);
        repairedPlanIds.add(occurrence.wakePlanId);
      }
    }

    for (final row in activeRowsByOccurrence.values) {
      if (participantPlanIds(row).any(blockedPlanIds.contains)) {
        continue;
      }
      final desired = desiredById[row.occurrenceId];
      if (desired != null && desired.wakePlanId == row.wakePlanId) {
        final adopted = desired.copyWith(
          platformAlarmId: row.platformAlarmId,
          reservationId: row.reservationId,
          reservationGeneration: row.reservationGeneration,
          updatedAt: now,
        );
        reconciledById[adopted.id] = adopted;
        changed.add(adopted);
        repairedPlanIds.add(adopted.wakePlanId);
      } else if (knownPlanIds.contains(row.wakePlanId)) {
        ownedNativeOnly.add(row);
        if (activePlanIds.contains(row.wakePlanId)) {
          scheduleCanonicalPlanIds.add(row.wakePlanId);
        }
      }
    }

    if (changed.isNotEmpty) {
      final persistenceError = await _trySaveAlarmOccurrences(changed);
      if (persistenceError != null) {
        for (final occurrence in changed) {
          recoveryPlanIds.add(occurrence.wakePlanId);
          persistenceErrorsByPlan[occurrence.wakePlanId] = persistenceError;
        }
      }
    }

    if (ownedNativeOnly.isNotEmpty) {
      CancelResult cancellation;
      var cancellationThrew = false;
      try {
        cancellation = await _nativeAlarmGateway.cancelOccurrences([
          for (final row in ownedNativeOnly)
            NativeAlarmCancelRequest(
              occurrenceId: row.occurrenceId,
              reservationId: row.reservationId,
              reservationGeneration: row.reservationGeneration,
              platformAlarmId: row.platformAlarmId,
            ),
        ]);
      } catch (_) {
        cancellationThrew = true;
        for (final row in ownedNativeOnly) {
          recoveryPlanIds.add(row.wakePlanId);
          blockedPlanIds.add(row.wakePlanId);
        }
        cancellation = CancelResult.fromRequestResults(
          requests: const [],
          results: const [],
        );
      }
      final failedKeys = cancellation.alarms
          .where((result) => !result.isSuccess)
          .map(
            (result) =>
                '${result.reservationId}/${result.occurrenceId}/${result.platformAlarmId}',
          )
          .toSet();
      final cancelledDecodedOrphans = <AlarmOccurrence>[];
      for (final row in ownedNativeOnly) {
        final key =
            '${row.reservationId}/${row.occurrenceId}/${row.platformAlarmId}';
        if (failedKeys.contains(key)) {
          recoveryPlanIds.add(row.wakePlanId);
          blockedPlanIds.add(row.wakePlanId);
        } else if (!cancellationThrew &&
            decodedOrphanIds.contains(row.occurrenceId)) {
          final occurrence = reconciledById[row.occurrenceId];
          if (occurrence != null) {
            if (unacknowledgedEventPlatformAlarmIds.contains(
              occurrence.platformAlarmId,
            )) {
              repairedPlanIds.add(occurrence.wakePlanId);
              continue;
            }
            final cancelled = switch (occurrence.status) {
              AlarmOccurrenceStatus.dismissed ||
              AlarmOccurrenceStatus.missed => occurrence.copyWith(
                platformAlarmId: null,
                failureReason: null,
                updatedAt: now,
              ),
              _ => occurrence.copyWith(
                status: AlarmOccurrenceStatus.cancelled,
                platformAlarmId: null,
                firedAt: null,
                dismissedAt: null,
                failureReason: null,
                updatedAt: now,
              ),
            };
            reconciledById[cancelled.id] = cancelled;
            cancelledDecodedOrphans.add(cancelled);
            repairedPlanIds.add(cancelled.wakePlanId);
          }
        }
      }
      if (cancelledDecodedOrphans.isNotEmpty) {
        final persistenceError = await _trySaveAlarmOccurrences(
          cancelledDecodedOrphans,
        );
        if (persistenceError != null) {
          for (final occurrence in cancelledDecodedOrphans) {
            recoveryPlanIds.add(occurrence.wakePlanId);
            blockedPlanIds.add(occurrence.wakePlanId);
            persistenceErrorsByPlan[occurrence.wakePlanId] = persistenceError;
          }
        }
      }
    }

    return WakePlanWholeInventoryPreparation(
      inventory: inventory,
      occurrences: reconciledById.values.toList(growable: false),
      recoveryPlanIds: recoveryPlanIds,
      repairedPlanIds: repairedPlanIds,
      blockedPlanIds: blockedPlanIds,
      scheduleCanonicalPlanIds: scheduleCanonicalPlanIds,
      persistenceErrorsByPlan: persistenceErrorsByPlan,
    );
  }

  WakePlanSchedulingResult _withInventoryRecovery(
    WakePlanSchedulingResult result,
    String? persistenceError,
  ) {
    return WakePlanSchedulingResult(
      wakePlanId: result.wakePlanId,
      status: WakePlanSchedulingStatus.recoveryRequired,
      changeState: WakePlanChangeState.recoveryRequired,
      scheduleResult: result.scheduleResult,
      cancelResult: result.cancelResult,
      occurrences: result.occurrences,
      warning: WakePlanSchedulingWarning.recoveryRequired(
        'Native alarm inventory repair is still required.',
      ),
      compensationScheduleResult: result.compensationScheduleResult,
      compensationCancelResult: result.compensationCancelResult,
      databaseState: persistenceError == null
          ? result.databaseState
          : WakePlanDatabaseState.unknown,
      persistenceError: _firstPersistenceError([
        result.persistenceError,
        persistenceError,
      ]),
    );
  }

  WakePlanSchedulingResult _inventoryRecoveryResult({
    required WakePlan plan,
    required List<AlarmOccurrence> occurrences,
    String? persistenceError,
  }) => _inventoryRecoveryResultForPlanId(
    wakePlanId: plan.id,
    occurrences: occurrences,
    persistenceError: persistenceError,
  );

  WakePlanSchedulingResult _inventoryRecoveryResultForPlanId({
    required String wakePlanId,
    required List<AlarmOccurrence> occurrences,
    String? persistenceError,
  }) {
    return WakePlanSchedulingResult(
      wakePlanId: wakePlanId,
      status: WakePlanSchedulingStatus.recoveryRequired,
      changeState: WakePlanChangeState.recoveryRequired,
      scheduleResult: ScheduleResult.fromRequestResults(
        requests: const [],
        results: const [],
      ),
      occurrences: occurrences,
      databaseState: persistenceError == null
          ? WakePlanDatabaseState.persisted
          : WakePlanDatabaseState.unknown,
      persistenceError: persistenceError,
      warning: WakePlanSchedulingWarning.recoveryRequired(
        'Native alarm inventory repair is still required.',
      ),
    );
  }

  Future<List<WakePlanSchedulingResult>> reconcile() {
    return reconcileSchedules();
  }

  Future<WakePlanSchedulingResult> editPlan(WakePlan plan) async {
    return _mutate(() => _editPlan(plan));
  }

  /// Drops any per-occurrence exception that no longer applies under
  /// [repeatRule] — either its original day is no longer a valid occurrence
  /// (e.g. its weekday was removed from the series), or (for a moved
  /// exception) its destination day falls at/after a new truncation point
  /// set via [deleteThisAndFollowing], which would otherwise let a moved
  /// alarm keep firing past a series the user asked to stop. Returns the
  /// dropped exceptions so a caller can restore them if the surrounding
  /// mutation ends up being rolled back.
  Future<List<WakePlanOccurrenceException>> _resolveEditedExceptions({
    required String wakePlanId,
    required RepeatRule repeatRule,
  }) async {
    final exceptions = await _store.fetchExceptionsForPlan(wakePlanId);
    final dropped = <WakePlanOccurrenceException>[];
    for (final exception in exceptions) {
      final until = repeatRule.until;
      final movedPastTruncation =
          exception.isMoved &&
          until != null &&
          exception.movedToDay!.compareTo(until) >= 0;
      // Skips and moves only exist within a repeating series. Kept on a
      // one-time plan they would silently silence or relocate its only alarm.
      if (repeatRule.type == RepeatType.oneTime ||
          !repeatRule.includes(exception.originalDay) ||
          movedPastTruncation) {
        await _store.deleteOccurrenceException(
          wakePlanId: wakePlanId,
          originalDay: exception.originalDay,
        );
        dropped.add(exception);
      }
    }
    return dropped;
  }

  /// Rewrites the exceptions of [plan] for a series that is about to be read
  /// in device time instead of the plan's zone.
  Future<
    ({
      List<WakePlanOccurrenceException> original,
      List<WakePlanOccurrenceException> rezoned,
    })
  >
  _moveExceptionsToDeviceTime(WakePlan plan, DateTime now) async {
    final original = await _store.fetchExceptionsForPlan(plan.id);
    final referenceDay = zoneReferenceDay(plan, now);
    final dayShift = plan
        .deviceWallClock(referenceDay)
        .day
        .differenceInDays(referenceDay);
    final rezoned = [
      for (final exception in original)
        _inDeviceTime(exception, plan: plan, dayShift: dayShift),
    ];
    await _replaceExceptions(remove: original, save: rezoned);
    return (original: original, rezoned: rezoned);
  }

  WakePlanOccurrenceException _inDeviceTime(
    WakePlanOccurrenceException exception, {
    required WakePlan plan,
    required int dayShift,
  }) {
    final originalDay = exception.originalDay.addDays(dayShift);
    final movedTime = exception.movedToTargetTime;
    // Without a time of its own a move follows the series, whose dates shift.
    if (movedTime == null) {
      return exception.copyWith(
        originalDay: originalDay,
        movedToDay: exception.movedToDay?.addDays(dayShift),
      );
    }
    final moved = plan.deviceWallClock(exception.movedToDay!, movedTime);
    return exception.copyWith(
      originalDay: originalDay,
      movedToDay: moved.day,
      movedToTargetTime: moved.time,
    );
  }

  /// Keeps the rows of [from]'s zone from standing for other instants in [to]'s:
  /// a row that would now read as an upcoming alarm at another time is retired,
  /// and alarms the user turned off move to the ids their instants have now.
  /// Returns the previous row of every id written, or null where there was none.
  Future<Map<String, AlarmOccurrence?>> _rezoneOccurrences({
    required WakePlan from,
    required WakePlan to,
    required DateTime now,
  }) async {
    final existing = {
      for (final row in await _store.fetchOccurrencesForPlan(from.id))
        row.id: row,
    };
    final written = <String, AlarmOccurrence>{};
    final upcoming = <DateTime>[];
    for (final row in existing.values) {
      final instant = from.instantOf(row.scheduledAt);
      final reread = to.instantOf(row.scheduledAt);
      final turnedOff = row.isUserDisabled && instant.isAfter(now);
      if (turnedOff) {
        upcoming.add(instant);
      }
      // An alarm that already rang, for one, still holds its reservation.
      final standsForAnother =
          row.status != AlarmOccurrenceStatus.cancelled &&
          !reread.isBefore(now) &&
          !reread.isAtSameMomentAs(instant);
      if (!turnedOff && !standsForAnother) {
        continue;
      }
      // There is no deleting a row. A cancelled one is neither reused nor
      // suppresses, and registering its id again raises the generation.
      written[row.id] = row.copyWith(
        status: AlarmOccurrenceStatus.cancelled,
        platformAlarmId: null,
        firedAt: null,
        dismissedAt: null,
        failureReason: null,
        updatedAt: now,
      );
    }
    for (final instant in upcoming) {
      final scheduledAt = to.wallClockAt(instant);
      final id = _occurrenceId(wakePlanId: to.id, scheduledAt: scheduledAt);
      final row = written[id] ?? existing[id];
      written[id] = row == null
          ? AlarmOccurrence(
              id: id,
              wakePlanId: to.id,
              scheduledAt: scheduledAt,
              status: AlarmOccurrenceStatus.userDisabled,
              createdAt: now,
              updatedAt: now,
            )
          : row.copyWith(
              status: AlarmOccurrenceStatus.userDisabled,
              platformAlarmId: null,
              firedAt: null,
              dismissedAt: null,
              failureReason: null,
              updatedAt: now,
            );
    }
    if (written.isNotEmpty) {
      await _store.saveAlarmOccurrences(written.values);
    }
    return {for (final id in written.keys) id: existing[id]};
  }

  Future<void> _restoreMovedOccurrences(
    String wakePlanId,
    Map<String, AlarmOccurrence?> rowsBeforeMove,
    DateTime now,
  ) async {
    final current = await _store.fetchOccurrencesForPlan(wakePlanId);
    await _store.saveAlarmOccurrences([
      for (final row in current)
        if (rowsBeforeMove.containsKey(row.id))
          (rowsBeforeMove[row.id] ??
                  row.copyWith(
                    status: AlarmOccurrenceStatus.cancelled,
                    platformAlarmId: null,
                    failureReason: null,
                  ))
              .copyWith(
                // Generations only move forward.
                reservationId: row.reservationId,
                reservationGeneration: row.reservationGeneration,
                updatedAt: now,
              ),
    ]);
  }

  Future<void> _replaceExceptions({
    required List<WakePlanOccurrenceException> remove,
    required List<WakePlanOccurrenceException> save,
  }) async {
    // Removed first: a shifted day can take the key of another exception.
    for (final exception in remove) {
      await _store.deleteOccurrenceException(
        wakePlanId: exception.wakePlanId,
        originalDay: exception.originalDay,
      );
    }
    for (final exception in save) {
      await _store.saveOccurrenceException(exception);
    }
  }

  Future<WakePlanSchedulingResult> _editPlan(
    WakePlan plan, {
    Future<void> Function()? onBeforeRestore,
  }) async {
    final now = _clock();
    final previousPlan = await _store.fetchWakePlan(plan.id);
    final pendingPlan = plan.copyWith(
      updatedAt: now,
      timeZoneId: plan.timeZoneId == deviceTimeZoneRequest
          ? await _newPlanTimeZoneId() ?? deviceTimeZoneRequest
          : plan.timeZoneId ?? previousPlan?.timeZoneId,
    );
    // Set when the series is about to be read in another zone than before.
    final rezonedFrom =
        previousPlan != null &&
            previousPlan.timeZoneId != null &&
            pendingPlan.timeZoneId != previousPlan.timeZoneId
        ? previousPlan
        : null;
    // Reading a ringing alarm's row in another zone would take away its stop.
    if (rezonedFrom != null) {
      final inventory = await _loadNativeInventory();
      final isRinging =
          inventory?.rows.any(
            (row) =>
                row.wakePlanId == plan.id &&
                row.status == NativeAlarmReservationStatus.ringing,
          ) ??
          false;
      if (isRinging) {
        return _failedMutationResult(
          wakePlanId: plan.id,
          status: WakePlanSchedulingStatus.cancelFailed,
          scheduleResult: null,
          cancelResult: null,
          occurrences: const [],
          warning: const WakePlanSchedulingWarning(
            kind: WakePlanSchedulingWarningKind.cancelFailed,
            message: 'Stop the ringing alarm before changing its time.',
          ),
        );
      }
    }
    ({
      List<WakePlanOccurrenceException> original,
      List<WakePlanOccurrenceException> rezoned,
    })?
    rezonedExceptions;
    var rowsBeforeMove = <String, AlarmOccurrence?>{};
    var droppedExceptions = <WakePlanOccurrenceException>[];

    // Days and times only mean something together with their zone, so a zone
    // change is never saved in part.
    Future<void> persistEdit() {
      return _store.transaction(() async {
        await _store.saveWakePlan(pendingPlan);
        if (rezonedFrom != null) {
          rezonedExceptions = await _moveExceptionsToDeviceTime(
            rezonedFrom,
            now,
          );
          rowsBeforeMove = await _rezoneOccurrences(
            from: rezonedFrom,
            to: pendingPlan,
            now: now,
          );
        }
        droppedExceptions = await _resolveEditedExceptions(
          wakePlanId: pendingPlan.id,
          repeatRule: pendingPlan.repeatRule,
        );
      });
    }

    // A zone change waits for the old zone's alarms to be cancelled, which also
    // settles the pending ones before their rows are converted.
    if (rezonedFrom == null) {
      await persistEdit();
    }

    Future<void> restoreExceptionsBeforeRestore({
      bool restorePreviousZone = true,
    }) async {
      // Undo whatever this edit did to the exceptions table — both what it
      // dropped for no longer fitting the new rule, and (via the caller's
      // hook) whatever skipOccurrence/moveOccurrence itself just wrote —
      // before the occurrence bundle gets rebuilt against [previousPlan],
      // or that rebuild will look for a canonical occurrence on a day this
      // edit's exception state still excludes/relocates.
      await _store.transaction(() async {
        for (final exception in droppedExceptions) {
          await _store.saveOccurrenceException(exception);
        }
        await onBeforeRestore?.call();
        final moved = rezonedExceptions;
        if (restorePreviousZone && rezonedFrom != null && moved != null) {
          await _replaceExceptions(remove: moved.rezoned, save: moved.original);
          await _restoreMovedOccurrences(pendingPlan.id, rowsBeforeMove, now);
          await _store.saveWakePlan(rezonedFrom.copyWith(updatedAt: now));
        }
      });
    }

    final cancelResult = await _cancelFutureReservedOccurrences(
      wakePlanId: pendingPlan.id,
      // The reservations being cancelled were made in the previous zone.
      timeZoneId: previousPlan == null
          ? pendingPlan.timeZoneId
          : previousPlan.timeZoneId,
      now: now,
      usePlanCancel: false,
    );
    if (!cancelResult.isSuccess) {
      if (previousPlan != null) {
        await restoreExceptionsBeforeRestore();
      }
      final restoration = previousPlan == null
          ? const WakePlanRestorationResult(
              scheduleResult: null,
              occurrences: [],
            )
          : await _restoreCancelledOccurrences(
              plan: previousPlan,
              occurrences: cancelResult.successfullyCancelledOccurrences,
              now: now,
            );
      final planPersistenceError = previousPlan == null
          ? null
          : await _trySaveWakePlan(previousPlan.copyWith(updatedAt: now));
      final persistenceError = _firstPersistenceError([
        cancelResult.persistenceError,
        restoration.persistenceError,
        planPersistenceError,
      ]);
      final restoredOccurrences = _mergeOccurrenceStates(
        cancelResult.persistedOccurrences,
        restoration.occurrences,
      );
      final isRecoveryRequired =
          cancelResult.hasUnresolvedNativeState ||
          persistenceError != null ||
          !restoration.isSuccess;
      return _failedMutationResult(
        wakePlanId: pendingPlan.id,
        status: isRecoveryRequired
            ? WakePlanSchedulingStatus.recoveryRequired
            : WakePlanSchedulingStatus.cancelFailed,
        scheduleResult: null,
        cancelResult: cancelResult.cancelResult,
        compensationScheduleResult: restoration.scheduleResult,
        occurrences: restoredOccurrences,
        databaseState:
            restoration.databaseStateKnown &&
                (cancelResult.persistenceError == null ||
                    cancelResult.successfullyCancelledOccurrences.isNotEmpty) &&
                planPersistenceError == null
            ? WakePlanDatabaseState.persisted
            : WakePlanDatabaseState.unknown,
        persistenceError: persistenceError,
        warning: !isRecoveryRequired
            ? WakePlanSchedulingWarning.cancelFailed(cancelResult)
            : WakePlanSchedulingWarning.recoveryRequired(
                'Wake plan cancellation could not be fully compensated.',
              ),
      );
    }

    if (rezonedFrom != null) {
      try {
        await persistEdit();
      } catch (_) {
        final restoration = await _restoreCancelledOccurrences(
          plan: rezonedFrom,
          occurrences: cancelResult.successfullyCancelledOccurrences,
          now: now,
        );
        if (restoration.isSuccess && restoration.persistenceError == null) {
          rethrow;
        }
        // The old alarms are missing, which a plain save error would hide.
        return _failedMutationResult(
          wakePlanId: pendingPlan.id,
          status: WakePlanSchedulingStatus.recoveryRequired,
          scheduleResult: null,
          cancelResult: cancelResult.cancelResult,
          compensationScheduleResult: restoration.scheduleResult,
          occurrences: restoration.occurrences,
          databaseState: restoration.databaseStateKnown
              ? WakePlanDatabaseState.persisted
              : WakePlanDatabaseState.unknown,
          persistenceError: restoration.persistenceError,
          warning: WakePlanSchedulingWarning.recoveryRequired(
            'Wake plan cancellation could not be fully compensated.',
          ),
        );
      }
    }
    final scheduleResult = await _generateAndSchedule(
      plan: pendingPlan,
      now: now,
      changeState: WakePlanChangeState.committed,
      cancelResult: cancelResult.cancelResult,
      existingOccurrences: await _store.fetchOccurrencesForPlan(pendingPlan.id),
      retiredOccurrences: cancelResult.successfullyCancelledOccurrences,
    );
    if ((scheduleResult.status == WakePlanSchedulingStatus.scheduleFailed ||
            scheduleResult.status ==
                WakePlanSchedulingStatus.recoveryRequired) &&
        previousPlan != null) {
      final replacementCancellation = await _cancelReplacementOccurrences(
        scheduleResult.occurrences,
        now: now,
      );
      if (!replacementCancellation.nativeCancellationComplete) {
        // Native state is still unresolved here, but the exceptions table is
        // fully ours to control — restore it now rather than leaving this
        // edit's skip/move dropped while everything else waits on recovery.
        // The plan stays as edited, so its exceptions stay in device time.
        await restoreExceptionsBeforeRestore(restorePreviousZone: false);
        return _failedMutationResult(
          wakePlanId: scheduleResult.wakePlanId,
          status: WakePlanSchedulingStatus.recoveryRequired,
          scheduleResult: scheduleResult.scheduleResult,
          cancelResult: scheduleResult.cancelResult,
          compensationCancelResult: replacementCancellation.cancelResult,
          occurrences: _mergeOccurrenceStates(
            cancelResult.persistedOccurrences,
            replacementCancellation.persistedOccurrences,
          ),
          databaseState: replacementCancellation.databaseStateKnown
              ? scheduleResult.databaseState
              : WakePlanDatabaseState.unknown,
          persistenceError: _firstPersistenceError([
            scheduleResult.persistenceError,
            replacementCancellation.persistenceError,
          ]),
          warning: WakePlanSchedulingWarning.recoveryRequired(
            'Replacement alarms could not be fully cancelled; recovery is required.',
          ),
        );
      }
      await restoreExceptionsBeforeRestore();
      final restoration = await _restoreCancelledOccurrences(
        plan: previousPlan,
        occurrences: cancelResult.successfullyCancelledOccurrences,
        generationFloors: replacementCancellation.persistedOccurrences,
        now: now,
      );
      final planPersistenceError = await _trySaveWakePlan(
        previousPlan.copyWith(updatedAt: now),
      );
      final persistenceError = _firstPersistenceError([
        scheduleResult.persistenceError,
        replacementCancellation.persistenceError,
        restoration.persistenceError,
        planPersistenceError,
      ]);
      final isRecoveryRequired =
          cancelResult.hasUnresolvedNativeState ||
          persistenceError != null ||
          !restoration.isSuccess;
      final recoveredOccurrences = _mergeOccurrenceStates(
        replacementCancellation.persistedOccurrences,
        restoration.occurrences,
      );
      return _failedMutationResult(
        wakePlanId: scheduleResult.wakePlanId,
        status: isRecoveryRequired
            ? WakePlanSchedulingStatus.recoveryRequired
            : scheduleResult.status,
        scheduleResult: scheduleResult.scheduleResult,
        cancelResult: scheduleResult.cancelResult,
        compensationCancelResult: replacementCancellation.cancelResult,
        compensationScheduleResult: restoration.scheduleResult,
        occurrences: recoveredOccurrences,
        databaseState:
            replacementCancellation.databaseStateKnown &&
                restoration.databaseStateKnown &&
                planPersistenceError == null
            ? WakePlanDatabaseState.persisted
            : WakePlanDatabaseState.unknown,
        persistenceError: persistenceError,
        warning: !isRecoveryRequired
            ? scheduleResult.warning!
            : WakePlanSchedulingWarning.recoveryRequired(
                'The previous schedule could not be fully restored.',
              ),
      );
    }
    return scheduleResult;
  }

  Future<WakePlanSchedulingResult> deletePlan(String wakePlanId) {
    return _mutate(() => _deletePlan(wakePlanId));
  }

  Future<WakePlanSchedulingResult> _deletePlan(String wakePlanId) async {
    final now = _clock();
    final previousPlan = await _store.fetchWakePlan(wakePlanId);
    final cancelResult = await _cancelFutureReservedOccurrences(
      wakePlanId: wakePlanId,
      timeZoneId: previousPlan?.timeZoneId,
      now: now,
      usePlanCancel: true,
    );
    if (!cancelResult.isSuccess) {
      final restoration = previousPlan == null
          ? const WakePlanRestorationResult(
              scheduleResult: null,
              occurrences: [],
            )
          : await _restoreCancelledOccurrences(
              plan: previousPlan,
              occurrences: cancelResult.successfullyCancelledOccurrences,
              now: now,
            );
      final occurrences = _mergeOccurrenceStates(
        cancelResult.persistedOccurrences,
        restoration.occurrences,
      );
      final persistenceError = _firstPersistenceError([
        cancelResult.persistenceError,
        restoration.persistenceError,
      ]);
      final isRecoveryRequired =
          cancelResult.hasUnresolvedNativeState ||
          persistenceError != null ||
          !restoration.isSuccess;
      return _failedMutationResult(
        wakePlanId: wakePlanId,
        status: isRecoveryRequired
            ? WakePlanSchedulingStatus.recoveryRequired
            : WakePlanSchedulingStatus.cancelFailed,
        scheduleResult: null,
        cancelResult: cancelResult.cancelResult,
        compensationScheduleResult: restoration.scheduleResult,
        occurrences: occurrences,
        databaseState:
            restoration.databaseStateKnown &&
                (cancelResult.persistenceError == null ||
                    cancelResult.successfullyCancelledOccurrences.isNotEmpty)
            ? WakePlanDatabaseState.persisted
            : WakePlanDatabaseState.unknown,
        persistenceError: persistenceError,
        warning: !isRecoveryRequired
            ? WakePlanSchedulingWarning.cancelFailed(cancelResult)
            : WakePlanSchedulingWarning.recoveryRequired(
                'Wake plan deletion cancellation could not be fully compensated.',
              ),
      );
    }

    try {
      await _store.softDeleteWakePlan(id: wakePlanId, updatedAt: now);
    } catch (error) {
      final restoration = previousPlan == null
          ? const WakePlanRestorationResult(
              scheduleResult: null,
              occurrences: [],
            )
          : await _restoreCancelledOccurrences(
              plan: previousPlan,
              occurrences: cancelResult.successfullyCancelledOccurrences,
              now: now,
            );
      return _failedMutationResult(
        wakePlanId: wakePlanId,
        status: WakePlanSchedulingStatus.recoveryRequired,
        scheduleResult: null,
        cancelResult: cancelResult.cancelResult,
        compensationScheduleResult: restoration.scheduleResult,
        occurrences: _mergeOccurrenceStates(
          cancelResult.persistedOccurrences,
          restoration.occurrences,
        ),
        databaseState: WakePlanDatabaseState.unknown,
        persistenceError: _firstPersistenceError([
          'Wake plan persistence failed: $error',
          restoration.persistenceError,
        ]),
        warning: WakePlanSchedulingWarning.recoveryRequired(
          'Wake plan deletion could not be persisted; recovery is required.',
        ),
      );
    }

    return WakePlanSchedulingResult(
      wakePlanId: wakePlanId,
      status: cancelResult.isSuccess
          ? WakePlanSchedulingStatus.deleted
          : WakePlanSchedulingStatus.cancelFailed,
      changeState: cancelResult.isSuccess
          ? WakePlanChangeState.committed
          : WakePlanChangeState.failed,
      scheduleResult: ScheduleResult.fromRequestResults(
        requests: const [],
        results: const [],
      ),
      cancelResult: cancelResult.cancelResult,
      occurrences: cancelResult.persistedOccurrences,
      warning: cancelResult.isSuccess
          ? null
          : WakePlanSchedulingWarning.cancelFailed(cancelResult),
    );
  }

  /// Skips a single future occurrence of [wakePlan] falling on [day],
  /// leaving the rest of the recurring series untouched. Equivalent to
  /// Google Calendar's "delete this event only" for a recurring event.
  Future<WakePlanSchedulingResult> skipOccurrence({
    required WakePlan wakePlan,
    required CalendarDay day,
  }) {
    return _mutate(() => _skipOccurrence(wakePlan: wakePlan, day: day));
  }

  Future<WakePlanSchedulingResult> _skipOccurrence({
    required WakePlan wakePlan,
    required CalendarDay day,
  }) async {
    final currentPlan = await _store.fetchWakePlan(wakePlan.id);
    if (currentPlan == null) {
      return _emptyResult(
        wakePlanId: wakePlan.id,
        status: WakePlanSchedulingStatus.scheduled,
      );
    }
    if (currentPlan.repeatRule.type == RepeatType.oneTime) {
      return _emptyResult(
        wakePlanId: currentPlan.id,
        status: WakePlanSchedulingStatus.scheduled,
      );
    }
    if (!currentPlan.occursOnConsideringHolidays(day, _holidaysSnapshot())) {
      return _emptyResult(
        wakePlanId: currentPlan.id,
        status: WakePlanSchedulingStatus.scheduled,
      );
    }

    final now = _clock();
    await _store.saveOccurrenceException(
      WakePlanOccurrenceException(
        wakePlanId: currentPlan.id,
        originalDay: day,
        type: WakePlanOccurrenceExceptionType.skipped,
        createdAt: now,
        updatedAt: now,
      ),
    );
    return _editPlan(
      currentPlan,
      // If the reschedule doesn't stick and the previous state has to be
      // restored, the restoration must be computed against the plan's
      // occurrences *without* this exception — otherwise it would look for
      // a canonical occurrence on the now-excepted day and fail to find one.
      onBeforeRestore: () => _store.deleteOccurrenceException(
        wakePlanId: currentPlan.id,
        originalDay: day,
      ),
    );
  }

  /// Clears any per-occurrence exception (skipped or moved) recorded for
  /// [wakePlan] on [day], restoring its natural occurrence.
  Future<WakePlanSchedulingResult> undoSkipOccurrence({
    required WakePlan wakePlan,
    required CalendarDay day,
  }) {
    return _mutate(() => _undoSkipOccurrence(wakePlan: wakePlan, day: day));
  }

  Future<WakePlanSchedulingResult> _undoSkipOccurrence({
    required WakePlan wakePlan,
    required CalendarDay day,
  }) async {
    final currentPlan = await _store.fetchWakePlan(wakePlan.id);
    if (currentPlan == null) {
      return _emptyResult(
        wakePlanId: wakePlan.id,
        status: WakePlanSchedulingStatus.scheduled,
      );
    }

    final previousException = await _fetchExceptionForDay(
      wakePlanId: currentPlan.id,
      day: day,
    );
    await _store.deleteOccurrenceException(
      wakePlanId: currentPlan.id,
      originalDay: day,
    );
    if (previousException == null) {
      return _editPlan(currentPlan);
    }
    return _editPlan(
      currentPlan,
      // If the reschedule doesn't stick, put the exception this undo just
      // deleted back — otherwise a failed undo would still permanently lose
      // the skip/move it was trying to reverse (mirrors [_skipOccurrence]).
      onBeforeRestore: () => _store.saveOccurrenceException(previousException),
    );
  }

  Future<WakePlanOccurrenceException?> _fetchExceptionForDay({
    required String wakePlanId,
    required CalendarDay day,
  }) async {
    final exceptions = await _store.fetchExceptionsForPlan(wakePlanId);
    for (final exception in exceptions) {
      if (exception.originalDay == day) {
        return exception;
      }
    }
    return null;
  }

  /// Moves a single future occurrence of [wakePlan] from [fromDay] to
  /// [toDay] (optionally also to a different [toTime]), leaving the rest of
  /// the recurring series untouched.
  Future<WakePlanSchedulingResult> moveOccurrence({
    required WakePlan wakePlan,
    required CalendarDay fromDay,
    required CalendarDay toDay,
    TimeOfDayMinutes? toTime,
  }) {
    return _mutate(
      () => _moveOccurrence(
        wakePlan: wakePlan,
        fromDay: fromDay,
        toDay: toDay,
        toTime: toTime,
      ),
    );
  }

  Future<WakePlanSchedulingResult> _moveOccurrence({
    required WakePlan wakePlan,
    required CalendarDay fromDay,
    required CalendarDay toDay,
    TimeOfDayMinutes? toTime,
  }) async {
    final currentPlan = await _store.fetchWakePlan(wakePlan.id);
    if (currentPlan == null) {
      return _emptyResult(
        wakePlanId: wakePlan.id,
        status: WakePlanSchedulingStatus.scheduled,
      );
    }
    if (currentPlan.repeatRule.type == RepeatType.oneTime) {
      return _emptyResult(
        wakePlanId: currentPlan.id,
        status: WakePlanSchedulingStatus.scheduled,
      );
    }
    final holidays = _holidaysSnapshot();
    if (!currentPlan.occursOnConsideringHolidays(fromDay, holidays)) {
      return _emptyResult(
        wakePlanId: currentPlan.id,
        status: WakePlanSchedulingStatus.scheduled,
      );
    }

    final exceptions = await _store.fetchExceptionsForPlan(currentPlan.id);
    final exceptionsByOriginalDay = {
      for (final exception in exceptions) exception.originalDay: exception,
    };
    // A skipped day can't also be moved (conflicting state) — but re-moving
    // an already-moved occurrence is a legitimate update, not a conflict.
    if (exceptionsByOriginalDay[fromDay]?.isSkipped ?? false) {
      return _emptyResult(
        wakePlanId: currentPlan.id,
        status: WakePlanSchedulingStatus.scheduled,
      );
    }

    final movedToDays = {
      for (final exception in exceptions)
        if (exception.isMoved && exception.originalDay != fromDay)
          exception.movedToDay!,
    };
    final collidesWithNaturalOccurrence =
        toDay != fromDay &&
        currentPlan.occursOnConsideringHolidays(toDay, holidays) &&
        !exceptionsByOriginalDay.containsKey(toDay);
    final collidesWithMovedOccurrence =
        toDay != fromDay && movedToDays.contains(toDay);
    if (collidesWithNaturalOccurrence || collidesWithMovedOccurrence) {
      throw ArgumentError.value(
        toDay,
        'toDay',
        'already has an occurrence of this wake plan',
      );
    }
    final until = currentPlan.repeatRule.until;
    if (until != null && toDay.compareTo(until) >= 0) {
      // A day at/after the series' truncation point would just be silently
      // dropped again by _resolveEditedExceptions the moment this is saved —
      // reject it up front instead of reporting a move that doesn't stick.
      throw ArgumentError.value(
        toDay,
        'toDay',
        'is at or after this series\' end date',
      );
    }

    final now = _clock();
    final movedTargetAt = currentPlan.instantOf(
      DateMinute(day: toDay, time: toTime ?? currentPlan.targetTime),
    );
    if (!movedTargetAt.isAfter(now)) {
      return _failedMutationResult(
        wakePlanId: currentPlan.id,
        status: WakePlanSchedulingStatus.scheduleFailed,
        scheduleResult: null,
        cancelResult: null,
        occurrences: const [],
        warning: const WakePlanSchedulingWarning(
          kind: WakePlanSchedulingWarningKind.scheduleFailed,
          message: 'Choose a future time for this occurrence.',
        ),
      );
    }
    final previousException = exceptionsByOriginalDay[fromDay];
    await _store.saveOccurrenceException(
      WakePlanOccurrenceException(
        wakePlanId: currentPlan.id,
        originalDay: fromDay,
        type: WakePlanOccurrenceExceptionType.moved,
        movedToDay: toDay,
        movedToTargetTime: toTime,
        createdAt: now,
        updatedAt: now,
      ),
    );
    return _editPlan(
      currentPlan,
      // Restore whatever exception state existed for this day before the
      // move attempt, computed *before* any restoration reschedule runs —
      // see the matching comment in [_skipOccurrence].
      onBeforeRestore: () => previousException == null
          ? _store.deleteOccurrenceException(
              wakePlanId: currentPlan.id,
              originalDay: fromDay,
            )
          : _store.saveOccurrenceException(previousException),
    );
  }

  /// Truncates [wakePlan]'s repeat rule so it stops producing occurrences
  /// from [fromDay] onward, leaving earlier occurrences untouched. Equivalent
  /// to Google Calendar's "delete this and following events".
  Future<WakePlanSchedulingResult> deleteThisAndFollowing({
    required WakePlan wakePlan,
    required CalendarDay fromDay,
  }) {
    return _mutate(
      () => _deleteThisAndFollowing(wakePlan: wakePlan, fromDay: fromDay),
    );
  }

  Future<WakePlanSchedulingResult> _deleteThisAndFollowing({
    required WakePlan wakePlan,
    required CalendarDay fromDay,
  }) async {
    final currentPlan = await _store.fetchWakePlan(wakePlan.id);
    if (currentPlan == null) {
      return _emptyResult(
        wakePlanId: wakePlan.id,
        status: WakePlanSchedulingStatus.scheduled,
      );
    }
    if (currentPlan.repeatRule.type == RepeatType.oneTime) {
      return _emptyResult(
        wakePlanId: currentPlan.id,
        status: WakePlanSchedulingStatus.scheduled,
      );
    }

    return _editPlan(
      currentPlan.copyWith(
        repeatRule: currentPlan.repeatRule.truncatedBefore(fromDay),
      ),
    );
  }

  Future<WakePlanSchedulingResult> _generateAndSchedule({
    required WakePlan plan,
    required DateTime now,
    required WakePlanChangeState changeState,
    CancelResult? cancelResult,
    List<AlarmOccurrence>? existingOccurrences,
    List<AlarmOccurrence> retiredOccurrences = const [],
  }) async {
    final occurrenceBundle = _advanceRetiredGenerations(
      bundle: await _buildOccurrenceBundle(plan: plan, now: now),
      retiredOccurrences: retiredOccurrences,
      existingOccurrences: existingOccurrences ?? const [],
    );
    if (_requiresFutureOccurrence(plan) &&
        !occurrenceBundle.hasActiveExceptions &&
        occurrenceBundle.occurrences.isEmpty) {
      return _emptyScheduleFailureResult(
        wakePlanId: plan.id,
        cancelResult: cancelResult,
      );
    }

    final existingById = {
      for (final occurrence in existingOccurrences ?? const <AlarmOccurrence>[])
        occurrence.id: occurrence,
    };
    final preparedOccurrences = <AlarmOccurrence>[];
    final pendingOccurrences = <AlarmOccurrence>[];
    for (final desired in occurrenceBundle.occurrences) {
      final existing = existingById[desired.id];
      if (_preservesAuthoritativeSuppression(
        plan: plan,
        existing: existing,
        desired: desired,
        now: now,
      )) {
        preparedOccurrences.add(existing!.copyWith(updatedAt: now));
        continue;
      }
      if (_hasUsableCreateReservation(
        plan: plan,
        existing: existing,
        desired: desired,
        now: now,
      )) {
        preparedOccurrences.add(existing!.copyWith(updatedAt: now));
      } else {
        preparedOccurrences.add(desired);
        pendingOccurrences.add(desired);
      }
    }

    if (pendingOccurrences.isEmpty) {
      return _successfulReconciliationResult(
        plan: plan,
        occurrences: preparedOccurrences,
      );
    }

    final pendingIds = pendingOccurrences.map((occurrence) => occurrence.id);
    final pendingIdSet = pendingIds.toSet();
    final pendingRequests = existingOccurrences == null
        ? occurrenceBundle.requests
        : occurrenceBundle.requests
              .where((request) => pendingIdSet.contains(request.occurrenceId))
              .toList(growable: false);
    await _store.saveAlarmOccurrences(pendingOccurrences);

    ScheduleResult scheduleResult;
    try {
      scheduleResult = await _nativeAlarmGateway.scheduleOccurrences(
        pendingRequests,
      );
      if (!scheduleResult.isSuccess) {
        _logScheduleFailure(scheduleResult);
      }
    } catch (error) {
      scheduleResult = _scheduleFailureResultForException(
        requests: pendingRequests,
        error: error,
      );
    }
    final completedOccurrences = _applyScheduleResult(
      occurrences: pendingOccurrences,
      scheduleResult: scheduleResult,
      updatedAt: now,
    );
    final persistenceError = await _trySaveAlarmOccurrences(
      completedOccurrences,
    );

    final completedById = {
      for (final occurrence in completedOccurrences) occurrence.id: occurrence,
    };
    final reconciledOccurrences = preparedOccurrences
        .map((occurrence) => completedById[occurrence.id] ?? occurrence)
        .toList(growable: false);

    final hasFailedOccurrences = reconciledOccurrences.any(
      (occurrence) =>
          occurrence.status == AlarmOccurrenceStatus.failed &&
          !_isLeftOutByLimit(occurrence),
    );
    final hasScheduleFailure =
        !_reservedAllThatFits(scheduleResult) || hasFailedOccurrences;
    final status = persistenceError != null
        ? WakePlanSchedulingStatus.recoveryRequired
        : hasScheduleFailure
        ? WakePlanSchedulingStatus.scheduleFailed
        : WakePlanSchedulingStatus.scheduled;
    return WakePlanSchedulingResult(
      wakePlanId: plan.id,
      status: status,
      changeState: persistenceError != null
          ? WakePlanChangeState.recoveryRequired
          : !hasScheduleFailure
          ? changeState
          : WakePlanChangeState.failed,
      scheduleResult: scheduleResult,
      cancelResult: cancelResult,
      occurrences: reconciledOccurrences,
      databaseState: persistenceError == null
          ? WakePlanDatabaseState.persisted
          : WakePlanDatabaseState.unknown,
      persistenceError: persistenceError,
      warning: persistenceError != null
          ? WakePlanSchedulingWarning.recoveryRequired(
              'Scheduled alarm results could not be persisted; recovery is required.',
            )
          : !hasScheduleFailure
          ? null
          : WakePlanSchedulingWarning.scheduleFailed(scheduleResult),
    );
  }

  /// Logs the per-occurrence reason behind a failed or partially failed
  /// [scheduleOccurrences] call. This is the only place that failure detail
  /// (native error text, which occurrences succeeded vs. failed) is
  /// available — without it, a schedule failure only ever reaches the user
  /// as the generic "some alarms could not be scheduled" message, with
  /// nothing in the logs to diagnose it by.
  void _logScheduleFailure(ScheduleResult result) {
    final failures = result.occurrences
        .where(
          (occurrence) => occurrence.status == ScheduleOccurrenceStatus.failure,
        )
        .map(
          (occurrence) =>
              '${occurrence.occurrenceId}: ${occurrence.failureReason}'
              '${occurrence.failureMessage != null ? ' (${occurrence.failureMessage})' : ''}',
        )
        .join('; ');
    developer.log(
      'WakePlanService: scheduleOccurrences failed, '
      'status=${result.status}, failures=[$failures]',
      name: 'WakePlanService',
      level: 900,
    );
  }

  /// Builds a synthetic all-failed [ScheduleResult] for a native-call
  /// exception, so a thrown error is handled exactly like a native-reported
  /// failure: it flows into [_applyScheduleResult] and the existing
  /// success/failure result building below the call site, and is logged
  /// through [_logScheduleFailure] for diagnosis, instead of crashing the
  /// caller or silently reaching the user as an unlogged generic failure.
  ScheduleResult _scheduleFailureResultForException({
    required List<NativeAlarmScheduleRequest> requests,
    required Object error,
  }) {
    final result = ScheduleResult.fromOccurrences([
      for (final request in requests)
        ScheduleOccurrenceResult.failure(
          occurrenceId: request.occurrenceId,
          wakePlanId: request.wakePlanId,
          reason: ScheduleFailureReason.nativeError,
          message: error.toString(),
          reservationId: request.reservationId,
          reservationGeneration: request.reservationGeneration,
        ),
    ]);
    _logScheduleFailure(result);
    return result;
  }

  bool _hasUsableCreateReservation({
    required WakePlan plan,
    required AlarmOccurrence? existing,
    required AlarmOccurrence desired,
    required DateTime now,
  }) {
    return existing != null &&
        existing.wakePlanId == desired.wakePlanId &&
        existing.scheduledAt == desired.scheduledAt &&
        (existing.status == AlarmOccurrenceStatus.scheduled ||
            existing.status == AlarmOccurrenceStatus.ringing) &&
        existing.hasNativeReservation &&
        (existing.status == AlarmOccurrenceStatus.ringing ||
            !plan.instantOf(existing.scheduledAt).isBefore(now));
  }

  Future<WakePlanSchedulingResult> _reconcilePlan({
    required WakePlan plan,
    required DateTime now,
    required WakePlanNativeInventorySnapshot? inventory,
    List<AlarmOccurrence>? persistedOccurrences,
    Set<String>? scheduleCandidateIds,
  }) async {
    final pendingEnableReconciliation = await _reconcilePendingEnables(
      plan: plan,
      occurrences:
          persistedOccurrences ?? await _store.fetchOccurrencesForPlan(plan.id),
      now: now,
      inventory: inventory,
    );
    final pendingDisableReconciliation = await _reconcilePendingDisables(
      plan: plan,
      occurrences: pendingEnableReconciliation.occurrences,
      now: now,
      inventory: inventory,
    );
    final existingOccurrences = pendingDisableReconciliation.occurrences;
    final existingById = {
      for (final occurrence in existingOccurrences) occurrence.id: occurrence,
    };
    final desiredBundle = await _buildOccurrenceBundle(plan: plan, now: now);
    if (desiredBundle.occurrences.isEmpty) {
      if (pendingEnableReconciliation.hasUnresolved ||
          pendingDisableReconciliation.hasUnresolved) {
        return _pendingDisableRecoveryResult(
          plan: plan,
          occurrences: existingOccurrences,
          persistenceError: _firstPersistenceError([
            pendingEnableReconciliation.persistenceError,
            pendingDisableReconciliation.persistenceError,
          ]),
        );
      }
      if (desiredBundle.hasActiveExceptions ||
          !_requiresFutureOccurrence(plan)) {
        return _successfulReconciliationResult(
          plan: plan,
          occurrences: const [],
        );
      }
      return _emptyScheduleFailureResult(wakePlanId: plan.id);
    }

    final pendingOccurrences = desiredBundle.occurrences
        .map((desired) {
          final existing = existingById[desired.id];
          if (_preservesAuthoritativeSuppression(
            plan: plan,
            existing: existing,
            desired: desired,
            now: now,
          )) {
            return null;
          }
          if (_hasValidNativeReservation(plan, existing, desired, now)) {
            return null;
          }
          if (scheduleCandidateIds != null &&
              !scheduleCandidateIds.contains(desired.id)) {
            return null;
          }
          if (existing == null) {
            return desired;
          }
          return existing.copyWith(
            status: AlarmOccurrenceStatus.scheduled,
            platformAlarmId: null,
            failureReason: null,
            // The native side rejects a retired generation.
            reservationGeneration:
                existing.status == AlarmOccurrenceStatus.cancelled
                ? existing.reservationGeneration + 1
                : existing.reservationGeneration,
            updatedAt: now,
          );
        })
        .whereType<AlarmOccurrence>()
        .toList(growable: false);
    final pendingIds = pendingOccurrences.map((occurrence) => occurrence.id);
    final pendingIdSet = pendingIds.toSet();
    final pendingById = {
      for (final occurrence in pendingOccurrences) occurrence.id: occurrence,
    };
    final pendingRequests = desiredBundle.requests
        .where((request) => pendingIdSet.contains(request.occurrenceId))
        .map((request) {
          final occurrence = pendingById[request.occurrenceId]!;
          return NativeAlarmScheduleRequest(
            occurrenceId: request.occurrenceId,
            reservationId: occurrence.reservationId,
            reservationGeneration: occurrence.reservationGeneration,
            wakePlanId: request.wakePlanId,
            scheduledAt: request.scheduledAt,
            targetAt: request.targetAt,
            indexInPlan: request.indexInPlan,
            totalInPlan: request.totalInPlan,
            soundId: request.soundId,
            vibrationEnabled: request.vibrationEnabled,
          );
        })
        .toList(growable: false);

    if (pendingOccurrences.isEmpty) {
      if (pendingEnableReconciliation.hasUnresolved ||
          pendingDisableReconciliation.hasUnresolved) {
        return _pendingDisableRecoveryResult(
          plan: plan,
          occurrences: desiredBundle.occurrences
              .map((desired) => existingById[desired.id] ?? desired)
              .toList(growable: false),
          persistenceError: _firstPersistenceError([
            pendingEnableReconciliation.persistenceError,
            pendingDisableReconciliation.persistenceError,
          ]),
        );
      }
      return _successfulReconciliationResult(
        plan: plan,
        occurrences: desiredBundle.occurrences
            .map((desired) => existingById[desired.id] ?? desired)
            .toList(growable: false),
      );
    }

    await _store.saveAlarmOccurrences(pendingOccurrences);
    // Deliberately left unguarded: `_reconcilePlan` only ever runs inside
    // `reconcileSchedules`' per-plan try/catch, which already turns a thrown
    // native-call error into an uncertain `recoveryRequired` result via
    // `_inventoryRecoveryResult` — the correct semantics for a possibly-
    // lost reply, since the native side effect may have actually gone
    // through. Catching here and synthesizing a definite `scheduleFailed`
    // result (as `_generateAndSchedule` does for create/edit, where nothing
    // else observes the exception) would misreport that uncertainty as a
    // hard failure and skip the outer recovery path.
    final scheduleResult = await _nativeAlarmGateway.scheduleOccurrences(
      pendingRequests,
    );
    if (!scheduleResult.isSuccess) {
      _logScheduleFailure(scheduleResult);
    }
    final completedOccurrences = _applyScheduleResult(
      occurrences: pendingOccurrences,
      scheduleResult: scheduleResult,
      updatedAt: now,
    );
    final schedulePersistenceError = await _trySaveAlarmOccurrences(
      completedOccurrences,
    );
    final persistenceError = _firstPersistenceError([
      pendingEnableReconciliation.persistenceError,
      pendingDisableReconciliation.persistenceError,
      schedulePersistenceError,
    ]);

    final completedById = {
      for (final occurrence in completedOccurrences) occurrence.id: occurrence,
    };
    final reconciledOccurrences = desiredBundle.occurrences
        .map(
          (desired) =>
              completedById[desired.id] ?? existingById[desired.id] ?? desired,
        )
        .toList(growable: false);
    final hasFailedOccurrences = completedOccurrences.any(
      (occurrence) =>
          occurrence.status == AlarmOccurrenceStatus.failed &&
          !_isLeftOutByLimit(occurrence),
    );
    final hasScheduleFailure =
        !_reservedAllThatFits(scheduleResult) || hasFailedOccurrences;
    final needsRecovery =
        persistenceError != null ||
        pendingEnableReconciliation.hasUnresolved ||
        pendingDisableReconciliation.hasUnresolved;
    return WakePlanSchedulingResult(
      wakePlanId: plan.id,
      status: needsRecovery
          ? WakePlanSchedulingStatus.recoveryRequired
          : hasScheduleFailure
          ? WakePlanSchedulingStatus.scheduleFailed
          : WakePlanSchedulingStatus.scheduled,
      changeState: needsRecovery
          ? WakePlanChangeState.recoveryRequired
          : hasScheduleFailure
          ? WakePlanChangeState.failed
          : WakePlanChangeState.committed,
      scheduleResult: scheduleResult,
      occurrences: reconciledOccurrences,
      databaseState: persistenceError == null
          ? WakePlanDatabaseState.persisted
          : WakePlanDatabaseState.unknown,
      persistenceError: persistenceError,
      warning: needsRecovery
          ? WakePlanSchedulingWarning.recoveryRequired(
              persistenceError != null
                  ? 'Reconciled alarm results could not be persisted; recovery is required.'
                  : 'An alarm state is still being reconciled; recovery is required.',
            )
          : hasScheduleFailure
          ? WakePlanSchedulingWarning.scheduleFailed(scheduleResult)
          : null,
    );
  }

  bool _isEligibleRecoveryMarker(
    WakePlan plan,
    AlarmOccurrence occurrence,
    DateTime now,
  ) {
    if (!plan.instantOf(occurrence.scheduledAt).isAfter(now)) {
      return false;
    }
    return occurrence.status == AlarmOccurrenceStatus.userDisablePending ||
        occurrence.status == AlarmOccurrenceStatus.userEnablePending ||
        (occurrence.status == AlarmOccurrenceStatus.scheduled &&
            !occurrence.hasNativeReservation);
  }

  /// Future occurrences of a one-time plan that reconciliation still has to
  /// register: interrupted mutations, and rows that are cancelled or failed
  /// although the plan still wants them. Occurrences without a row are
  /// registered too when the plan has a cancelled or failed row, which is what
  /// an unfinished registration or replacement leaves, or when there is no row
  /// on the plan's date at all (none saved yet, or the date has just changed).
  Future<Set<String>> _oneTimeRecoveryOccurrenceIds({
    required WakePlan plan,
    required DateTime now,
    required List<AlarmOccurrence> persistedOccurrences,
  }) async {
    final persistedById = {
      for (final occurrence in persistedOccurrences) occurrence.id: occurrence,
    };
    bool isUnregistered(AlarmOccurrenceStatus? status) =>
        status == AlarmOccurrenceStatus.cancelled ||
        status == AlarmOccurrenceStatus.failed;
    final date = plan.repeatRule.oneTimeDate!;
    final includesMissing =
        persistedOccurrences.any((row) => isUnregistered(row.status)) ||
        !persistedOccurrences.any(
          (row) =>
              row.scheduledAt.day == date ||
              row.scheduledAt.day == date.addDays(-1),
        );
    final desiredIds = await _canonicalFutureOccurrenceIds(
      plan: plan,
      now: now,
    );
    return {
      for (final occurrence in persistedOccurrences)
        if (_isEligibleRecoveryMarker(plan, occurrence, now)) occurrence.id,
      for (final id in desiredIds)
        if (isUnregistered(persistedById[id]?.status) ||
            (includesMissing && persistedById[id] == null))
          id,
    };
  }

  Future<Set<String>> _canonicalFutureOccurrenceIds({
    required WakePlan plan,
    required DateTime now,
  }) async {
    final bundle = await _buildOccurrenceBundle(plan: plan, now: now);
    return bundle.occurrences
        .where(
          (occurrence) => plan.instantOf(occurrence.scheduledAt).isAfter(now),
        )
        .map((occurrence) => occurrence.id)
        .toSet();
  }

  bool _isCanonicalOccurrenceForPlan({
    required AlarmOccurrence occurrence,
    required WakePlan plan,
    required List<WakePlanOccurrenceException> exceptions,
  }) {
    final scheduledAt = plan.instantOf(occurrence.scheduledAt);
    for (final targetDay in [
      occurrence.scheduledAt.day,
      occurrence.scheduledAt.day.addDays(1),
    ]) {
      final targetTimes = [
        if (plan.occursOn(targetDay)) plan.targetTime,
        // A moved instance rings on a day and time that the repeat rule alone
        // does not produce.
        for (final exception in exceptions)
          if (exception.isMoved && exception.movedToDay == targetDay)
            exception.movedToTargetTime ?? plan.targetTime,
      ];
      for (final targetTime in targetTimes) {
        final targetAt = plan.instantOf(
          DateMinute(day: targetDay, time: targetTime),
        );
        final startAt = targetStartAt(
          targetAt: targetAt,
          startOffset: plan.startOffset,
        );
        if (scheduledAt.isBefore(startAt) || scheduledAt.isAfter(targetAt)) {
          continue;
        }
        if (scheduledAt == targetAt ||
            scheduledAt.difference(startAt).inMinutes %
                    plan.interval.inMinutes ==
                0) {
          return true;
        }
      }
    }
    return false;
  }

  bool _hasPastEditRetirementSignature({
    required AlarmOccurrence occurrence,
    required WakePlan plan,
    required List<WakePlanOccurrenceException> exceptions,
  }) {
    final retainsRetirableIdentity = switch (occurrence.status) {
      AlarmOccurrenceStatus.scheduled ||
      AlarmOccurrenceStatus.ringing ||
      AlarmOccurrenceStatus.dismissed ||
      AlarmOccurrenceStatus.missed => occurrence.hasNativeReservation,
      _ => false,
    };
    return retainsRetirableIdentity &&
        !_isCanonicalOccurrenceForPlan(
          occurrence: occurrence,
          plan: plan,
          exceptions: exceptions,
        );
  }

  bool _hasValidNativeReservation(
    WakePlan plan,
    AlarmOccurrence? existing,
    AlarmOccurrence desired,
    DateTime now,
  ) {
    if (existing == null ||
        !existing.hasNativeReservation ||
        (existing.status != AlarmOccurrenceStatus.scheduled &&
            existing.status != AlarmOccurrenceStatus.ringing)) {
      return false;
    }

    return existing.scheduledAt == desired.scheduledAt &&
        (existing.status == AlarmOccurrenceStatus.ringing ||
            !plan.instantOf(existing.scheduledAt).isBefore(now));
  }

  bool _preservesAuthoritativeSuppression({
    required WakePlan plan,
    required AlarmOccurrence? existing,
    required AlarmOccurrence desired,
    required DateTime now,
  }) {
    if (existing == null) {
      return false;
    }
    final existingAt = plan.instantOf(existing.scheduledAt);
    final preservesStatus = switch (existing.status) {
      AlarmOccurrenceStatus.userDisabled => !existing.hasNativeReservation,
      AlarmOccurrenceStatus.userDisablePending => true,
      AlarmOccurrenceStatus.userEnablePending => true,
      AlarmOccurrenceStatus.unknownPersisted => true,
      AlarmOccurrenceStatus.dismissed ||
      AlarmOccurrenceStatus.missed => !existingAt.isAfter(now),
      _ => false,
    };
    return preservesStatus &&
        existing.wakePlanId == desired.wakePlanId &&
        existing.scheduledAt == desired.scheduledAt &&
        (existing.status == AlarmOccurrenceStatus.dismissed ||
            existing.status == AlarmOccurrenceStatus.missed ||
            !existingAt.isBefore(now));
  }

  Future<WakePlanPendingEnableReconciliation> _reconcilePendingEnables({
    required WakePlan plan,
    required List<AlarmOccurrence> occurrences,
    required DateTime now,
    required WakePlanNativeInventorySnapshot? inventory,
  }) async {
    final reconciled = <AlarmOccurrence>[];
    var hasUnresolved = false;
    for (final occurrence in occurrences) {
      if (occurrence.status != AlarmOccurrenceStatus.userEnablePending ||
          !plan.instantOf(occurrence.scheduledAt).isAfter(now)) {
        reconciled.add(occurrence);
        continue;
      }

      final observation = _observeNativeReservationInInventory(
        occurrenceId: occurrence.id,
        wakePlanId: occurrence.wakePlanId,
        reservationId: occurrence.reservationId,
        reservationGeneration: occurrence.reservationGeneration,
        inventory: inventory,
      );
      if (!observation.isAuthoritative) {
        hasUnresolved = true;
        reconciled.add(occurrence);
        continue;
      }

      final activeRow = observation.activeRow;
      reconciled.add(
        occurrence.copyWith(
          status: AlarmOccurrenceStatus.scheduled,
          platformAlarmId: activeRow?.platformAlarmId,
          reservationId: activeRow?.reservationId ?? occurrence.reservationId,
          reservationGeneration:
              activeRow?.reservationGeneration ??
              occurrence.reservationGeneration + 1,
          failureReason: null,
          updatedAt: now,
        ),
      );
    }

    final originalById = {
      for (final occurrence in occurrences) occurrence.id: occurrence,
    };
    final changed = reconciled
        .where((occurrence) {
          final original = originalById[occurrence.id]!;
          return original.status != occurrence.status ||
              original.platformAlarmId != occurrence.platformAlarmId ||
              original.reservationId != occurrence.reservationId ||
              original.reservationGeneration !=
                  occurrence.reservationGeneration ||
              original.updatedAt != occurrence.updatedAt;
        })
        .toList(growable: false);
    final persistenceError = changed.isEmpty
        ? null
        : await _trySaveAlarmOccurrences(changed);
    return WakePlanPendingEnableReconciliation(
      occurrences: persistenceError == null ? reconciled : occurrences,
      hasUnresolved: hasUnresolved || persistenceError != null,
      persistenceError: persistenceError,
    );
  }

  Future<WakePlanPendingDisableReconciliation> _reconcilePendingDisables({
    required WakePlan plan,
    required List<AlarmOccurrence> occurrences,
    required DateTime now,
    required WakePlanNativeInventorySnapshot? inventory,
  }) async {
    final reconciled = <AlarmOccurrence>[];
    var hasUnresolved = false;
    for (final occurrence in occurrences) {
      if (occurrence.status != AlarmOccurrenceStatus.userDisablePending ||
          !plan.instantOf(occurrence.scheduledAt).isAfter(now)) {
        reconciled.add(occurrence);
        continue;
      }

      final observation = _observeNativeReservationInInventory(
        occurrenceId: occurrence.id,
        wakePlanId: occurrence.wakePlanId,
        reservationId: occurrence.reservationId,
        reservationGeneration: occurrence.reservationGeneration,
        inventory: inventory,
      );
      if (observation.hasAmbiguousActiveRows) {
        hasUnresolved = true;
        reconciled.add(occurrence);
        continue;
      }
      if (observation.isAuthoritative && observation.activeRow == null) {
        reconciled.add(
          occurrence.copyWith(
            status: AlarmOccurrenceStatus.userDisabled,
            platformAlarmId: null,
            updatedAt: now,
          ),
        );
        continue;
      }
      final platformAlarmId =
          observation.activeRow?.platformAlarmId ?? occurrence.platformAlarmId;
      if (platformAlarmId == null) {
        hasUnresolved = true;
        reconciled.add(occurrence);
        continue;
      }

      try {
        final result = await _nativeAlarmGateway.cancelOccurrences([
          NativeAlarmCancelRequest(
            occurrenceId: occurrence.id,
            reservationId:
                observation.activeRow?.reservationId ??
                occurrence.reservationId,
            reservationGeneration:
                observation.activeRow?.reservationGeneration ??
                occurrence.reservationGeneration,
            platformAlarmId: platformAlarmId,
          ),
        ]);
        if (!result.isSuccess) {
          hasUnresolved = true;
          reconciled.add(
            occurrence.copyWith(
              platformAlarmId: occurrence.platformAlarmId,
              updatedAt: now,
            ),
          );
          continue;
        }
        reconciled.add(
          occurrence.copyWith(
            status: AlarmOccurrenceStatus.userDisabled,
            platformAlarmId: null,
            updatedAt: now,
          ),
        );
      } catch (_) {
        hasUnresolved = true;
        reconciled.add(
          occurrence.copyWith(
            platformAlarmId: occurrence.platformAlarmId,
            updatedAt: now,
          ),
        );
      }
    }
    final originalById = {
      for (final occurrence in occurrences) occurrence.id: occurrence,
    };
    final changed = reconciled
        .where((occurrence) {
          final original = originalById[occurrence.id]!;
          return original.status != occurrence.status ||
              original.platformAlarmId != occurrence.platformAlarmId ||
              original.updatedAt != occurrence.updatedAt;
        })
        .toList(growable: false);
    String? persistenceError;
    if (changed.isNotEmpty) {
      persistenceError = await _trySaveAlarmOccurrences(changed);
      if (persistenceError != null) {
        hasUnresolved = true;
      }
    }
    return WakePlanPendingDisableReconciliation(
      occurrences: persistenceError == null ? reconciled : occurrences,
      hasUnresolved: hasUnresolved,
      persistenceError: persistenceError,
    );
  }

  WakePlanSchedulingResult _pendingDisableRecoveryResult({
    required WakePlan plan,
    required List<AlarmOccurrence> occurrences,
    String? persistenceError,
  }) {
    return WakePlanSchedulingResult(
      wakePlanId: plan.id,
      status: WakePlanSchedulingStatus.recoveryRequired,
      changeState: WakePlanChangeState.recoveryRequired,
      scheduleResult: ScheduleResult.fromRequestResults(
        requests: const [],
        results: const [],
      ),
      occurrences: occurrences,
      databaseState: persistenceError == null
          ? WakePlanDatabaseState.persisted
          : WakePlanDatabaseState.unknown,
      persistenceError: persistenceError,
      warning: WakePlanSchedulingWarning.recoveryRequired(
        persistenceError == null
            ? 'An alarm state is still being reconciled; recovery is required.'
            : 'The completed alarm cancellation could not be persisted; recovery is required.',
      ),
    );
  }

  WakePlanSchedulingResult _successfulReconciliationResult({
    required WakePlan plan,
    required List<AlarmOccurrence> occurrences,
  }) {
    return WakePlanSchedulingResult(
      wakePlanId: plan.id,
      status: WakePlanSchedulingStatus.scheduled,
      changeState: WakePlanChangeState.committed,
      scheduleResult: ScheduleResult.fromRequestResults(
        requests: const [],
        results: const [],
      ),
      occurrences: occurrences,
    );
  }

  bool _requiresFutureOccurrence(WakePlan plan) {
    // A series truncated by "delete this and following" may have nothing left
    // to ring, which is what the user asked for.
    return plan.isEnabled &&
        !plan.isDeleted &&
        plan.status != WakePlanStatus.finished &&
        plan.repeatRule.until == null;
  }

  WakePlanSchedulingResult _emptyScheduleFailureResult({
    required String wakePlanId,
    CancelResult? cancelResult,
  }) {
    final scheduleResult = ScheduleResult(
      status: ScheduleResultStatus.failure,
      occurrences: const [],
    );
    return WakePlanSchedulingResult(
      wakePlanId: wakePlanId,
      status: WakePlanSchedulingStatus.scheduleFailed,
      changeState: WakePlanChangeState.failed,
      scheduleResult: scheduleResult,
      cancelResult: cancelResult,
      occurrences: const [],
      warning: WakePlanSchedulingWarning.emptySchedule(),
    );
  }

  Future<WakePlanOccurrenceBundle> _buildOccurrenceBundle({
    required WakePlan plan,
    required DateTime now,
  }) async {
    final exceptions = await _store.fetchExceptionsForPlan(plan.id);
    final today = plan.wallClockAt(now).day;
    var startDay = today;
    var endExclusive = today.addDays(_rollingScheduleDays);
    // The rolling horizon only works for plans that are replenished later. A
    // one-time plan has to be registered however far away its date is.
    final oneTimeDate = plan.repeatRule.oneTimeDate;
    if (oneTimeDate != null && oneTimeDate.compareTo(endExclusive) >= 0) {
      startDay = oneTimeDate;
      endExclusive = oneTimeDate.addDays(1);
    }
    final occurrencePlan = _occurrencePlanner.plan(
      wakePlan: plan,
      startDay: startDay,
      endExclusive: endExclusive,
      // Native alarms must always be strictly future. Advancing the planner's
      // boundary by the smallest DateTime unit also lets its weekly fallback
      // search run when the only occurrence in the current horizon is due now.
      now: now.add(const Duration(microseconds: 1)),
      holidays: _holidaysSnapshot(),
      exceptions: exceptions,
    );
    final createdOccurrences = <AlarmOccurrence>[];
    final requests = <NativeAlarmScheduleRequest>[];
    final seenScheduleTimes = <DateMinute>{};
    final createdAt = now;

    for (final instance in occurrencePlan.wakeInstances) {
      final uniqueDrafts = instance.occurrences
          .where((draft) {
            if (!plan.instantOf(draft.scheduledAt).isAfter(now)) {
              return false;
            }
            return seenScheduleTimes.add(draft.scheduledAt);
          })
          .toList(growable: false);

      for (final draft in uniqueDrafts) {
        final occurrence = AlarmOccurrence(
          id: _occurrenceId(
            wakePlanId: plan.id,
            scheduledAt: draft.scheduledAt,
          ),
          wakePlanId: plan.id,
          scheduledAt: draft.scheduledAt,
          status: AlarmOccurrenceStatus.scheduled,
          createdAt: createdAt,
          updatedAt: createdAt,
        );
        createdOccurrences.add(occurrence);
      }
    }

    for (var index = 0; index < createdOccurrences.length; index += 1) {
      final occurrence = createdOccurrences[index];
      final targetAt = _targetAtFor(
        occurrence.scheduledAt,
        occurrencePlan.wakeInstances,
      );
      requests.add(
        NativeAlarmScheduleRequest(
          occurrenceId: occurrence.id,
          wakePlanId: occurrence.wakePlanId,
          scheduledAt: plan.instantOf(occurrence.scheduledAt),
          targetAt: plan.instantOf(targetAt),
          indexInPlan: index,
          totalInPlan: createdOccurrences.length,
          soundId: plan.soundId,
          vibrationEnabled: plan.vibrationEnabled,
          reservationId: occurrence.reservationId,
          reservationGeneration: occurrence.reservationGeneration,
        ),
      );
    }

    return WakePlanOccurrenceBundle(
      occurrences: createdOccurrences,
      requests: requests,
      exceptions: exceptions,
      // Only an exception that could still affect today or a future day
      // explains an otherwise-empty bundle — a stale exception from a day
      // that has already passed shouldn't excuse a plan with genuinely no
      // upcoming occurrences.
      hasActiveExceptions: exceptions.any(
        (exception) =>
            exception.originalDay.compareTo(startDay) >= 0 ||
            (exception.isMoved &&
                exception.movedToDay!.compareTo(startDay) >= 0),
      ),
    );
  }

  /// An occurrence keeps its own reservation for life. Registering it again
  /// after that reservation was cancelled needs a newer generation, because
  /// the native side rejects a retired one.
  WakePlanOccurrenceBundle _advanceRetiredGenerations({
    required WakePlanOccurrenceBundle bundle,
    required List<AlarmOccurrence> retiredOccurrences,
    required List<AlarmOccurrence> existingOccurrences,
  }) {
    final retiredById = {
      for (final occurrence in retiredOccurrences)
        if (occurrence.platformAlarmId == null) occurrence.id: occurrence,
    };
    final existingById = {
      for (final occurrence in existingOccurrences) occurrence.id: occurrence,
    };
    final occurrences = <AlarmOccurrence>[];
    final requests = <NativeAlarmScheduleRequest>[];
    for (var index = 0; index < bundle.occurrences.length; index += 1) {
      var occurrence = bundle.occurrences[index];
      final request = bundle.requests[index];
      final retired = retiredById[occurrence.id];
      final prior = existingById[occurrence.id] ?? retired;
      if (prior != null) {
        final isRetired =
            retired != null || prior.status == AlarmOccurrenceStatus.cancelled;
        final generation = max(
          prior.reservationGeneration,
          retired?.reservationGeneration ?? 0,
        );
        occurrence = occurrence.copyWith(
          reservationId: prior.reservationId,
          reservationGeneration: isRetired ? generation + 1 : generation,
        );
      }
      occurrences.add(occurrence);
      requests.add(
        NativeAlarmScheduleRequest(
          occurrenceId: occurrence.id,
          reservationId: occurrence.reservationId,
          reservationGeneration: occurrence.reservationGeneration,
          wakePlanId: occurrence.wakePlanId,
          scheduledAt: request.scheduledAt,
          targetAt: request.targetAt,
          indexInPlan: request.indexInPlan,
          totalInPlan: request.totalInPlan,
          soundId: request.soundId,
          vibrationEnabled: request.vibrationEnabled,
        ),
      );
    }
    return WakePlanOccurrenceBundle(
      occurrences: occurrences,
      requests: requests,
      hasActiveExceptions: bundle.hasActiveExceptions,
      exceptions: bundle.exceptions,
    );
  }

  List<AlarmOccurrence> _applyScheduleResult({
    required List<AlarmOccurrence> occurrences,
    required ScheduleResult scheduleResult,
    required DateTime updatedAt,
  }) {
    final resultsById = {
      for (final result in scheduleResult.occurrences)
        result.occurrenceId: result,
    };

    return occurrences
        .map((occurrence) {
          final result = resultsById[occurrence.id];
          if (result == null) {
            return occurrence.copyWith(
              status: AlarmOccurrenceStatus.failed,
              failureReason: ScheduleFailureReason.nativeError.name,
              updatedAt: updatedAt,
            );
          }
          if (result.isSuccess) {
            return occurrence.copyWith(
              platformAlarmId: result.platformAlarmId,
              updatedAt: updatedAt,
            );
          }

          return occurrence.copyWith(
            status: result.platformAlarmId == null
                ? AlarmOccurrenceStatus.failed
                : AlarmOccurrenceStatus.scheduled,
            platformAlarmId: result.platformAlarmId,
            failureReason: result.platformAlarmId == null
                ? result.failureReason?.name ?? 'unknown'
                : null,
            updatedAt: updatedAt,
          );
        })
        .toList(growable: false);
  }

  Future<WakePlanCancelFutureResult> _cancelFutureReservedOccurrences({
    required String wakePlanId,
    required String? timeZoneId,
    required DateTime now,
    required bool usePlanCancel,
  }) async {
    final reserved = await _store.fetchReservedOccurrencesForPlan(wakePlanId);
    final futureReserved = reserved
        .where((occurrence) {
          return !instantInZone(
            occurrence.scheduledAt,
            timeZoneId,
          ).isBefore(now);
        })
        .toList(growable: false);
    final inventory = futureReserved.isEmpty
        ? const WakePlanNativeInventorySnapshot(
            rows: <NativeAlarmInventoryRow>[],
            isAuthoritative: true,
          )
        : await _loadNativeInventory();
    final cancellableFutureReserved = <AlarmOccurrence>[];
    final cancellableIds = <String>{};
    final unresolvedWithoutId = <AlarmOccurrence>[];
    final resolvedWithoutId = <AlarmOccurrence>[];
    final discoveredPlatformIds = <String>{};
    for (final occurrence in futureReserved) {
      final observation = _observeNativeReservationInInventory(
        occurrenceId: occurrence.id,
        wakePlanId: occurrence.wakePlanId,
        reservationId: occurrence.reservationId,
        reservationGeneration: occurrence.reservationGeneration,
        inventory: inventory,
      );
      if (observation.hasAmbiguousActiveRows) {
        unresolvedWithoutId.add(occurrence);
        continue;
      }
      if (observation.isAuthoritative && observation.activeRow == null) {
        resolvedWithoutId.add(
          _resolveAuthoritativeCancellationAbsence(
            occurrence: occurrence,
            now: now,
          ),
        );
        continue;
      }
      if (occurrence.platformAlarmId != null) {
        final observedPlatformAlarmId = observation.activeRow?.platformAlarmId;
        cancellableFutureReserved.add(
          observedPlatformAlarmId == null ||
                  observedPlatformAlarmId == occurrence.platformAlarmId
              ? occurrence
              : occurrence.copyWith(
                  platformAlarmId: observedPlatformAlarmId,
                  updatedAt: now,
                ),
        );
        cancellableIds.add(occurrence.id);
        if (observedPlatformAlarmId != null &&
            observedPlatformAlarmId != occurrence.platformAlarmId) {
          discoveredPlatformIds.add(occurrence.id);
        }
        continue;
      }
      final needsConservativeCancellation =
          (occurrence.status == AlarmOccurrenceStatus.unknownPersisted ||
              occurrence.status == AlarmOccurrenceStatus.userDisablePending ||
              occurrence.status == AlarmOccurrenceStatus.userEnablePending) &&
          !instantInZone(occurrence.scheduledAt, timeZoneId).isBefore(now) &&
          !cancellableIds.contains(occurrence.id);
      if (!needsConservativeCancellation) {
        continue;
      }
      if (occurrence.platformAlarmId != null) {
        cancellableFutureReserved.add(occurrence);
        cancellableIds.add(occurrence.id);
        continue;
      }
      final discoveredId = observation.activeRow?.platformAlarmId;
      if (discoveredId == null) {
        if (!observation.isAuthoritative) {
          unresolvedWithoutId.add(occurrence);
          continue;
        }
        resolvedWithoutId.add(
          _resolveAuthoritativeCancellationAbsence(
            occurrence: occurrence,
            now: now,
          ),
        );
        continue;
      }
      cancellableFutureReserved.add(
        occurrence.copyWith(platformAlarmId: discoveredId, updatedAt: now),
      );
      cancellableIds.add(occurrence.id);
      discoveredPlatformIds.add(occurrence.id);
    }
    final cancellation = await _cancelOccurrences(
      occurrences: List.unmodifiable(cancellableFutureReserved),
      now: now,
      usePlanCancel: usePlanCancel,
      clearPlatformIdOnFailureFor: discoveredPlatformIds,
    );
    final resolvedPersistenceError = resolvedWithoutId.isEmpty
        ? null
        : await _trySaveAlarmOccurrences(resolvedWithoutId);
    if (unresolvedWithoutId.isEmpty && resolvedWithoutId.isEmpty) {
      return cancellation;
    }
    return WakePlanCancelFutureResult(
      cancelResult: cancellation.cancelResult,
      persistedOccurrences: _mergeOccurrenceStates(
        cancellation.persistedOccurrences,
        [...resolvedWithoutId, ...unresolvedWithoutId],
      ),
      successfullyCancelledOccurrences: _mergeOccurrenceStates(
        cancellation.successfullyCancelledOccurrences,
        resolvedWithoutId
            .where(
              (occurrence) =>
                  occurrence.status == AlarmOccurrenceStatus.cancelled,
            )
            .toList(growable: false),
      ),
      databaseStateKnown:
          cancellation.databaseStateKnown && resolvedPersistenceError == null,
      hasUnresolvedNativeState:
          cancellation.hasUnresolvedNativeState ||
          unresolvedWithoutId.isNotEmpty,
      persistenceError: _firstPersistenceError([
        cancellation.persistenceError,
        resolvedPersistenceError,
      ]),
    );
  }

  AlarmOccurrence _resolveAuthoritativeCancellationAbsence({
    required AlarmOccurrence occurrence,
    required DateTime now,
  }) {
    final status = switch (occurrence.status) {
      AlarmOccurrenceStatus.userDisablePending =>
        AlarmOccurrenceStatus.userDisabled,
      AlarmOccurrenceStatus.unknownPersisted =>
        AlarmOccurrenceStatus.unknownPersisted,
      _ => AlarmOccurrenceStatus.cancelled,
    };
    return occurrence.copyWith(
      status: status,
      platformAlarmId: null,
      failureReason: null,
      updatedAt: now,
    );
  }

  Future<WakePlanCancelFutureResult> _cancelOccurrences({
    required List<AlarmOccurrence> occurrences,
    required DateTime now,
    required bool usePlanCancel,
    Set<String> clearPlatformIdOnFailureFor = const {},
  }) async {
    final cancellableOccurrences = occurrences
        .where((occurrence) => occurrence.platformAlarmId != null)
        .toList(growable: false);
    final cancellationInventory = cancellableOccurrences.isEmpty
        ? null
        : await _loadNativeInventory();
    final requests = cancellableOccurrences
        .map(
          (occurrence) => NativeAlarmCancelRequest(
            occurrenceId: occurrence.id,
            reservationId: _reservationIdForCancellation(
              occurrence: occurrence,
              inventory: cancellationInventory,
            ),
            reservationGeneration: _reservationGenerationForCancellation(
              occurrence: occurrence,
              inventory: cancellationInventory,
            ),
            platformAlarmId: occurrence.platformAlarmId!,
          ),
        )
        .toList(growable: false);

    CancelResult cancelResult;
    var cancellationResponseUncertain = false;
    try {
      cancelResult = usePlanCancel
          ? await _nativeAlarmGateway.cancelPlan(requests)
          : await _nativeAlarmGateway.cancelOccurrences(requests);
    } catch (error) {
      cancellationResponseUncertain = true;
      cancelResult = CancelResult.fromRequestResults(
        requests: requests,
        results: [
          for (final request in requests)
            CancelAlarmResult.failure(
              occurrenceId: request.occurrenceId,
              platformAlarmId: request.platformAlarmId,
              reservationId: request.reservationId,
              reservationGeneration: request.reservationGeneration,
              reason: CancelFailureReason.nativeError,
              message: 'Native cancellation response failed: $error',
            ),
        ],
      );
    }
    final successKeys = cancelResult.alarms
        .where((alarm) => alarm.isSuccess)
        .map(_cancelKey)
        .toSet();
    final failureKeys = cancelResult.alarms
        .where((alarm) => !alarm.isSuccess)
        .map(_cancelKey)
        .toSet();
    final failedDiscoveredPlatformIds = cancellableOccurrences
        .where((occurrence) {
          if (!clearPlatformIdOnFailureFor.contains(occurrence.id)) {
            return false;
          }
          return failureKeys.contains(
            _cancelRequestKey(
              occurrenceId: occurrence.id,
              platformAlarmId: occurrence.platformAlarmId!,
            ),
          );
        })
        .map((occurrence) => occurrence.id)
        .toSet();
    final persistedOccurrences = cancellableOccurrences
        .map((occurrence) {
          final key = _cancelRequestKey(
            occurrenceId: occurrence.id,
            platformAlarmId: occurrence.platformAlarmId!,
          );
          if (successKeys.contains(key)) {
            final status = switch (occurrence.status) {
              AlarmOccurrenceStatus.unknownPersisted =>
                AlarmOccurrenceStatus.unknownPersisted,
              AlarmOccurrenceStatus.userDisablePending =>
                AlarmOccurrenceStatus.userDisabled,
              _ => AlarmOccurrenceStatus.cancelled,
            };
            return occurrence.copyWith(
              status: status,
              platformAlarmId: null,
              updatedAt: now,
            );
          }
          if (failureKeys.contains(key)) {
            final requiresInventoryRecovery =
                cancellationResponseUncertain ||
                failedDiscoveredPlatformIds.contains(occurrence.id);
            final uncertainStatus = switch (occurrence.status) {
              AlarmOccurrenceStatus.unknownPersisted =>
                AlarmOccurrenceStatus.unknownPersisted,
              AlarmOccurrenceStatus.userDisablePending =>
                AlarmOccurrenceStatus.userDisablePending,
              AlarmOccurrenceStatus.userEnablePending ||
              AlarmOccurrenceStatus.scheduled =>
                AlarmOccurrenceStatus.userEnablePending,
              _ => occurrence.status,
            };
            return occurrence.copyWith(
              status: requiresInventoryRecovery
                  ? uncertainStatus
                  : occurrence.status,
              platformAlarmId:
                  !cancellationResponseUncertain &&
                      failedDiscoveredPlatformIds.contains(occurrence.id)
                  ? null
                  : occurrence.platformAlarmId,
              failureReason: null,
              updatedAt: now,
            );
          }
          return occurrence;
        })
        .toList(growable: false);

    final persistenceError = persistedOccurrences.isEmpty
        ? null
        : await _trySaveAlarmOccurrences(persistedOccurrences);

    return WakePlanCancelFutureResult(
      cancelResult: cancelResult,
      persistedOccurrences: persistedOccurrences,
      databaseStateKnown: persistenceError == null,
      hasUnresolvedNativeState:
          cancellationResponseUncertain ||
          failedDiscoveredPlatformIds.isNotEmpty,
      persistenceError: persistenceError,
      successfullyCancelledOccurrences: persistedOccurrences
          .where((occurrence) {
            return cancellableOccurrences.any((original) {
              final key = _cancelRequestKey(
                occurrenceId: original.id,
                platformAlarmId: original.platformAlarmId!,
              );
              return original.id == occurrence.id && successKeys.contains(key);
            });
          })
          .toList(growable: false),
    );
  }

  Future<WakePlanCancelFutureResult> _cancelReplacementOccurrences(
    List<AlarmOccurrence> occurrences, {
    required DateTime now,
  }) async {
    final cancellation = await _cancelOccurrences(
      occurrences: occurrences,
      now: now,
      usePlanCancel: false,
    );
    return WakePlanCancelFutureResult(
      cancelResult: cancellation.cancelResult,
      persistedOccurrences: _mergeOccurrenceStates(
        occurrences,
        cancellation.persistedOccurrences,
      ),
      databaseStateKnown: cancellation.databaseStateKnown,
      hasUnresolvedNativeState: cancellation.hasUnresolvedNativeState,
      persistenceError: cancellation.persistenceError,
      successfullyCancelledOccurrences:
          cancellation.successfullyCancelledOccurrences,
    );
  }

  Future<WakePlanRestorationResult> _restoreCancelledOccurrences({
    required WakePlan plan,
    required List<AlarmOccurrence> occurrences,
    required DateTime now,
    List<AlarmOccurrence> generationFloors = const [],
  }) async {
    if (occurrences.isEmpty) {
      return const WakePlanRestorationResult(
        scheduleResult: null,
        occurrences: [],
      );
    }

    final preservedSuppressions = occurrences
        .where(
          (occurrence) =>
              occurrence.status == AlarmOccurrenceStatus.unknownPersisted ||
              occurrence.status == AlarmOccurrenceStatus.userDisablePending ||
              occurrence.status == AlarmOccurrenceStatus.userDisabled,
        )
        .map(
          (occurrence) => occurrence.copyWith(
            status:
                occurrence.status == AlarmOccurrenceStatus.userDisablePending
                ? AlarmOccurrenceStatus.userDisabled
                : occurrence.status,
            platformAlarmId: null,
            updatedAt: now,
          ),
        )
        .toList(growable: false);
    final generationFloorByReservation = <String, int>{};
    for (final occurrence in generationFloors) {
      final current = generationFloorByReservation[occurrence.reservationId];
      if (current == null || current < occurrence.reservationGeneration) {
        generationFloorByReservation[occurrence.reservationId] =
            occurrence.reservationGeneration;
      }
    }
    final restorableOccurrences = occurrences
        .where(
          (occurrence) =>
              occurrence.status != AlarmOccurrenceStatus.unknownPersisted &&
              occurrence.status != AlarmOccurrenceStatus.userDisablePending &&
              occurrence.status != AlarmOccurrenceStatus.userDisabled,
        )
        .map((occurrence) {
          final generationFloor =
              generationFloorByReservation[occurrence.reservationId];
          final currentGeneration =
              generationFloor == null ||
                  occurrence.reservationGeneration > generationFloor
              ? occurrence.reservationGeneration
              : generationFloor;
          return occurrence.copyWith(
            reservationGeneration: currentGeneration + 1,
          );
        })
        .toList(growable: false);
    if (restorableOccurrences.isEmpty) {
      final persistenceError = await _trySaveAlarmOccurrences(
        preservedSuppressions,
      );
      return WakePlanRestorationResult(
        scheduleResult: null,
        occurrences: preservedSuppressions,
        databaseStateKnown: persistenceError == null,
        persistenceError: persistenceError,
      );
    }

    final pendingOccurrences = restorableOccurrences
        .map(
          (occurrence) => occurrence.copyWith(
            status: AlarmOccurrenceStatus.scheduled,
            platformAlarmId: null,
            failureReason: null,
            updatedAt: now,
          ),
        )
        .toList(growable: false);
    final restorationRequests = await _buildRestorationRequests(
      plan: plan,
      occurrences: restorableOccurrences,
      now: now,
    );
    if (restorationRequests == null) {
      final scheduleResult = ScheduleResult.fromOccurrences([
        for (final occurrence in pendingOccurrences)
          ScheduleOccurrenceResult.failure(
            occurrenceId: occurrence.id,
            wakePlanId: occurrence.wakePlanId,
            reservationId: occurrence.reservationId,
            reservationGeneration: occurrence.reservationGeneration,
            reason: ScheduleFailureReason.nativeError,
            message: 'Could not map occurrence to its owning wake instance.',
          ),
      ]);
      final restoredOccurrences = _applyScheduleResult(
        occurrences: pendingOccurrences,
        scheduleResult: scheduleResult,
        updatedAt: now,
      );
      final mergedOccurrences = _mergeOccurrenceStates(
        preservedSuppressions,
        restoredOccurrences,
      );
      final persistenceError = await _trySaveAlarmOccurrences(
        mergedOccurrences,
      );
      return WakePlanRestorationResult(
        scheduleResult: scheduleResult,
        occurrences: mergedOccurrences,
        databaseStateKnown: persistenceError == null,
        persistenceError: persistenceError,
      );
    }
    ScheduleResult scheduleResult;
    try {
      scheduleResult = await _nativeAlarmGateway.scheduleOccurrences(
        restorationRequests,
      );
      if (!scheduleResult.isSuccess) {
        _logScheduleFailure(scheduleResult);
      }
    } catch (error) {
      scheduleResult = ScheduleResult.fromOccurrences([
        for (final occurrence in pendingOccurrences)
          ScheduleOccurrenceResult.failure(
            occurrenceId: occurrence.id,
            wakePlanId: occurrence.wakePlanId,
            reservationId: occurrence.reservationId,
            reservationGeneration: occurrence.reservationGeneration,
            reason: ScheduleFailureReason.nativeError,
            message: 'Native alarm restoration response was uncertain: $error',
          ),
      ]);
      _logScheduleFailure(scheduleResult);
      final mergedOccurrences = _mergeOccurrenceStates(
        preservedSuppressions,
        pendingOccurrences,
      );
      final persistenceError = await _trySaveAlarmOccurrences(
        mergedOccurrences,
      );
      return WakePlanRestorationResult(
        scheduleResult: scheduleResult,
        occurrences: mergedOccurrences,
        databaseStateKnown: persistenceError == null,
        persistenceError: persistenceError,
      );
    }
    final restoredOccurrences = _applyScheduleResult(
      occurrences: pendingOccurrences,
      scheduleResult: scheduleResult,
      updatedAt: now,
    );
    final mergedOccurrences = _mergeOccurrenceStates(
      preservedSuppressions,
      restoredOccurrences,
    );
    final persistenceError = await _trySaveAlarmOccurrences(mergedOccurrences);
    return WakePlanRestorationResult(
      toleratesAlarmLimit:
          _coverageNoticeLead != null && _reservedAllThatFits(scheduleResult),
      scheduleResult: scheduleResult,
      occurrences: mergedOccurrences,
      databaseStateKnown: persistenceError == null,
      persistenceError: persistenceError,
    );
  }

  Future<String?> _trySaveAlarmOccurrences(
    Iterable<AlarmOccurrence> occurrences,
  ) async {
    try {
      await _store.saveAlarmOccurrences(occurrences);
      return null;
    } catch (error) {
      return 'Alarm occurrence persistence failed: $error';
    }
  }

  String _reservationIdForCancellation({
    required AlarmOccurrence occurrence,
    required WakePlanNativeInventorySnapshot? inventory,
  }) {
    final platformAlarmId = occurrence.platformAlarmId;
    if (platformAlarmId == null || inventory?.isAuthoritative != true) {
      return occurrence.reservationId;
    }
    final matches = inventory!.rows
        .where(
          (row) =>
              row.occurrenceId == occurrence.id &&
              row.wakePlanId == occurrence.wakePlanId &&
              row.platformAlarmId == platformAlarmId &&
              ((row.reservationId == occurrence.reservationId &&
                      row.reservationGeneration ==
                          occurrence.reservationGeneration) ||
                  (occurrence.reservationId == occurrence.id &&
                      occurrence.reservationGeneration == 0 &&
                      row.reservationGeneration == 0)),
        )
        .toList(growable: false);
    return matches.length == 1
        ? matches.single.reservationId
        : occurrence.reservationId;
  }

  int _reservationGenerationForCancellation({
    required AlarmOccurrence occurrence,
    required WakePlanNativeInventorySnapshot? inventory,
  }) {
    final platformAlarmId = occurrence.platformAlarmId;
    if (platformAlarmId == null || inventory?.isAuthoritative != true) {
      return occurrence.reservationGeneration;
    }
    final matches = inventory!.rows
        .where(
          (row) =>
              row.occurrenceId == occurrence.id &&
              row.wakePlanId == occurrence.wakePlanId &&
              row.platformAlarmId == platformAlarmId &&
              ((row.reservationId == occurrence.reservationId &&
                      row.reservationGeneration ==
                          occurrence.reservationGeneration) ||
                  (occurrence.reservationId == occurrence.id &&
                      occurrence.reservationGeneration == 0 &&
                      row.reservationGeneration == 0)),
        )
        .toList(growable: false);
    return matches.length == 1
        ? matches.single.reservationGeneration
        : occurrence.reservationGeneration;
  }

  Future<String?> _trySaveWakePlan(WakePlan plan) async {
    try {
      await _store.saveWakePlan(plan);
      return null;
    } catch (error) {
      return 'Wake plan persistence failed: $error';
    }
  }

  String? _firstPersistenceError(Iterable<String?> errors) {
    for (final error in errors) {
      if (error != null) {
        return error;
      }
    }
    return null;
  }

  Future<List<NativeAlarmScheduleRequest>?> _buildRestorationRequests({
    required WakePlan plan,
    required List<AlarmOccurrence> occurrences,
    required DateTime now,
  }) async {
    final canonicalRequests = (await _buildOccurrenceBundle(
      plan: plan,
      now: now,
    )).requests;
    final canonicalById = {
      for (final request in canonicalRequests) request.occurrenceId: request,
    };
    final canonicalByScheduledAt = {
      for (final request in canonicalRequests) request.scheduledAt: request,
    };
    final matchedRequests = <NativeAlarmScheduleRequest>[];
    for (final occurrence in occurrences) {
      final canonical =
          canonicalById[occurrence.id] ??
          canonicalByScheduledAt[plan.instantOf(occurrence.scheduledAt)];
      if (canonical == null) {
        return null;
      }
      matchedRequests.add(
        NativeAlarmScheduleRequest(
          occurrenceId: occurrence.id,
          wakePlanId: occurrence.wakePlanId,
          scheduledAt: plan.instantOf(occurrence.scheduledAt),
          targetAt: canonical.targetAt,
          indexInPlan: canonical.indexInPlan,
          totalInPlan: canonical.totalInPlan,
          soundId: plan.soundId,
          vibrationEnabled: plan.vibrationEnabled,
          reservationId: occurrence.reservationId,
          reservationGeneration: occurrence.reservationGeneration,
        ),
      );
    }
    return matchedRequests;
  }

  List<AlarmOccurrence> _mergeOccurrenceStates(
    List<AlarmOccurrence> base,
    List<AlarmOccurrence> overlay,
  ) {
    final byId = <String, AlarmOccurrence>{
      for (final occurrence in base) occurrence.id: occurrence,
    };
    for (final occurrence in overlay) {
      byId[occurrence.id] = occurrence;
    }
    return byId.values.toList(growable: false);
  }

  WakePlanSchedulingResult _failedMutationResult({
    required String wakePlanId,
    required WakePlanSchedulingStatus status,
    required ScheduleResult? scheduleResult,
    required CancelResult? cancelResult,
    required List<AlarmOccurrence> occurrences,
    required WakePlanSchedulingWarning warning,
    ScheduleResult? compensationScheduleResult,
    CancelResult? compensationCancelResult,
    WakePlanDatabaseState databaseState = WakePlanDatabaseState.persisted,
    String? persistenceError,
  }) {
    return WakePlanSchedulingResult(
      wakePlanId: wakePlanId,
      status: status,
      changeState: status == WakePlanSchedulingStatus.recoveryRequired
          ? WakePlanChangeState.recoveryRequired
          : WakePlanChangeState.failed,
      scheduleResult:
          scheduleResult ??
          ScheduleResult.fromRequestResults(
            requests: const [],
            results: const [],
          ),
      cancelResult: cancelResult,
      occurrences: occurrences,
      warning: warning,
      compensationScheduleResult: compensationScheduleResult,
      compensationCancelResult: compensationCancelResult,
      databaseState: databaseState,
      persistenceError: persistenceError,
    );
  }
}

WakePlanSchedulingResult _emptyResult({
  required String wakePlanId,
  required WakePlanSchedulingStatus status,
}) {
  return WakePlanSchedulingResult(
    wakePlanId: wakePlanId,
    status: status,
    changeState: WakePlanChangeState.committed,
    scheduleResult: ScheduleResult.fromRequestResults(
      requests: const [],
      results: const [],
    ),
    occurrences: const [],
  );
}

CalendarDay? nextWakePlanTargetDay({
  required WakePlan plan,
  required DateTime now,
  Set<CalendarDay> holidays = const {},
  Iterable<WakePlanOccurrenceException> exceptions = const [],
}) {
  final exceptionsByOriginalDay = {
    for (final exception in exceptions) exception.originalDay: exception,
  };
  final today = plan.wallClockAt(now).day;
  for (var offset = 0; offset <= 370; offset += 1) {
    final day = today.addDays(offset);
    if (!occursOnConsideringExceptions(
      wakePlan: plan,
      day: day,
      holidays: holidays,
      exceptionsByOriginalDay: exceptionsByOriginalDay,
    )) {
      continue;
    }
    if (plan.targetInstant(day).isBefore(now)) {
      continue;
    }
    return day;
  }

  return null;
}

/// The plan day whose offset to the device zone stands for the whole series,
/// which can differ between dates around daylight saving transitions: the next
/// upcoming one.
CalendarDay zoneReferenceDay(WakePlan plan, DateTime now) {
  return nextWakePlanTargetDay(plan: plan, now: now) ??
      plan.repeatRule.oneTimeDate ??
      plan.wallClockAt(now).day;
}

DateMinute _targetAtFor(
  DateMinute scheduledAt,
  List<WakeInstanceDraft> instances,
) {
  for (final instance in instances) {
    if (instance.occurrences.any((draft) => draft.scheduledAt == scheduledAt)) {
      return instance.targetAt;
    }
  }

  return scheduledAt;
}

String _occurrenceId({
  required String wakePlanId,
  required DateMinute scheduledAt,
}) {
  return [
    wakePlanId,
    scheduledAt.day.daysSinceUnixEpoch,
    scheduledAt.time.minutesSinceMidnight,
  ].join(':');
}

String _cancelKey(CancelAlarmResult alarm) {
  return _cancelRequestKey(
    occurrenceId: alarm.occurrenceId,
    platformAlarmId: alarm.platformAlarmId,
  );
}

String _cancelRequestKey({
  required String occurrenceId,
  required String platformAlarmId,
}) {
  return '$occurrenceId\u0000$platformAlarmId';
}
