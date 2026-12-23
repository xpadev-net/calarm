import 'package:drift/drift.dart';

import '../../../../core/time/time.dart';
import '../../domain/wake_plan_domain.dart';
import 'wake_plan_database.dart';

class WakePlanReconciliationSnapshot {
  WakePlanReconciliationSnapshot({
    required List<WakePlan> plans,
    required List<AlarmOccurrence> occurrences,
    Set<String> corruptPlanIds = const {},
    Set<String> corruptOccurrenceIds = const {},
    Set<String> corruptOccurrenceWakePlanIds = const {},
  }) : plans = List.unmodifiable(plans),
       occurrences = List.unmodifiable(occurrences),
       corruptPlanIds = Set.unmodifiable(corruptPlanIds),
       corruptOccurrenceIds = Set.unmodifiable(corruptOccurrenceIds),
       corruptOccurrenceWakePlanIds = Set.unmodifiable(
         corruptOccurrenceWakePlanIds,
       );

  final List<WakePlan> plans;
  final List<AlarmOccurrence> occurrences;
  final Set<String> corruptPlanIds;
  final Set<String> corruptOccurrenceIds;
  final Set<String> corruptOccurrenceWakePlanIds;
}

class _PersistedReservationIdentity {
  const _PersistedReservationIdentity({
    required this.occurrenceId,
    required this.reservationId,
    required this.wakePlanId,
    required this.generation,
    required this.reservationWasExplicit,
  });

  final String occurrenceId;
  final String reservationId;
  final String wakePlanId;
  final int generation;
  final bool reservationWasExplicit;
}

class AlarmOccurrencePlatformMatchSnapshot {
  AlarmOccurrencePlatformMatchSnapshot({
    required List<AlarmOccurrence> occurrences,
    required Set<String> corruptPlatformAlarmIds,
  }) : occurrences = List.unmodifiable(occurrences),
       corruptPlatformAlarmIds = Set.unmodifiable(corruptPlatformAlarmIds);

  final List<AlarmOccurrence> occurrences;
  final Set<String> corruptPlatformAlarmIds;
}

class AlarmOccurrenceDismissalIntent {
  const AlarmOccurrenceDismissalIntent({
    required this.occurrence,
    required this.requestedAt,
    required this.platformAlarmId,
  });

  final AlarmOccurrence occurrence;
  final DateTime requestedAt;
  final String? platformAlarmId;
}

enum AlarmOccurrenceDismissalPreparationStatus {
  ready,
  notFound,
  alreadyDismissed,
  noLongerEligible,
}

class AlarmOccurrenceDismissalPreparation {
  const AlarmOccurrenceDismissalPreparation._({
    required this.status,
    this.intent,
  });

  const AlarmOccurrenceDismissalPreparation.ready(
    AlarmOccurrenceDismissalIntent intent,
  ) : this._(
        status: AlarmOccurrenceDismissalPreparationStatus.ready,
        intent: intent,
      );

  const AlarmOccurrenceDismissalPreparation.notFound()
    : this._(status: AlarmOccurrenceDismissalPreparationStatus.notFound);

  const AlarmOccurrenceDismissalPreparation.alreadyDismissed()
    : this._(
        status: AlarmOccurrenceDismissalPreparationStatus.alreadyDismissed,
      );

  const AlarmOccurrenceDismissalPreparation.noLongerEligible()
    : this._(
        status: AlarmOccurrenceDismissalPreparationStatus.noLongerEligible,
      );

  final AlarmOccurrenceDismissalPreparationStatus status;
  final AlarmOccurrenceDismissalIntent? intent;
}

class WakePlanRepository {
  WakePlanRepository(this._database);

  static const Duration oneTimeHistoryRetention = Duration(minutes: 30);
  static const Duration occurrenceHistoryRetention = Duration(days: 30);
  static const int _appSettingsId = 1;

  final WakePlanDatabase _database;

  /// Runs [action] so that the writes it makes persist together or not at all.
  Future<T> transaction<T>(Future<T> Function() action) {
    return _database.transaction(action);
  }

  Future<void> saveWakePlan(WakePlan plan) {
    return _database
        .into(_database.wakePlanRows)
        .insertOnConflictUpdate(_wakePlanCompanion(plan));
  }

  Future<WakePlan?> fetchWakePlan(
    String id, {
    bool includeDeleted = false,
  }) async {
    final query = _database.select(_database.wakePlanRows)
      ..where((row) => row.id.equals(id));
    final row = await query.getSingleOrNull();
    if (row == null) {
      return null;
    }

    final plan = _tryWakePlanFromRow(row);
    if (plan == null) {
      return null;
    }
    if (!includeDeleted && plan.isDeleted) {
      return null;
    }

    return plan;
  }

  Future<List<WakePlan>> fetchWakePlans({
    required DateTime now,
    bool includeDeleted = false,
    bool includeExpiredOneTimeHistory = false,
  }) async {
    final query = _database.select(_database.wakePlanRows);
    if (!includeDeleted) {
      query.where((row) => row.status.isNotValue(WakePlanStatus.deleted.name));
    }
    if (!includeExpiredOneTimeHistory) {
      // Only keeps old history out of the read; the exact check below needs
      // each plan's zone. Two days cover the difference between any two zones.
      final cutoffDay =
          CalendarDay.fromDateTime(
            now.subtract(oneTimeHistoryRetention),
          ).daysSinceUnixEpoch -
          2;
      query.where(
        (row) =>
            (row.repeatType.equals(RepeatType.oneTime.name) &
                    row.oneTimeDateDays.isSmallerThanValue(cutoffDay))
                .not(),
      );
    }
    query.orderBy([(row) => OrderingTerm.asc(row.targetTimeMinutes)]);
    final rows = await query.get();

    return rows
        .map(_tryWakePlanFromRow)
        .whereType<WakePlan>()
        .where((plan) => includeDeleted || !plan.isDeleted)
        .where(
          (plan) =>
              includeExpiredOneTimeHistory ||
              !_isExpiredOneTimePlan(plan: plan, now: now),
        )
        .toList(growable: false);
  }

  Future<List<WakePlan>> fetchWakePlansForCalendarRange({
    required CalendarDay start,
    required CalendarDay end,
    bool includeDisabled = false,
    bool includeDeleted = false,
  }) async {
    if (end.compareTo(start) < 0) {
      throw ArgumentError.value(end, 'end', 'must not be before start');
    }

    final query = _database.select(_database.wakePlanRows);
    if (!includeDeleted) {
      query.where((row) => row.status.isNotValue(WakePlanStatus.deleted.name));
    }
    if (!includeDisabled) {
      query.where((row) => row.isEnabled.equals(true));
    }
    final rows = await query.get();
    return rows
        .map(_tryWakePlanFromRow)
        .whereType<WakePlan>()
        .where((plan) => _planIntersectsRange(plan, start, end))
        .toList(growable: false);
  }

  Future<void> softDeleteWakePlan({
    required String id,
    required DateTime updatedAt,
  }) async {
    final rowsUpdated =
        await (_database.update(
          _database.wakePlanRows,
        )..where((row) => row.id.equals(id))).write(
          WakePlanRowsCompanion(
            isEnabled: const Value(false),
            status: Value(WakePlanStatus.deleted.name),
            updatedAt: Value(updatedAt),
          ),
        );
    if (rowsUpdated == 0) {
      throw StateError('WakePlan not found: $id');
    }
  }

  Future<List<WakePlanOccurrenceException>> fetchExceptionsForPlan(
    String wakePlanId,
  ) async {
    final query = _database.select(_database.wakePlanOccurrenceExceptionRows)
      ..where((row) => row.wakePlanId.equals(wakePlanId));
    final rows = await query.get();
    return rows
        .map(_tryOccurrenceExceptionFromRow)
        .whereType<WakePlanOccurrenceException>()
        .toList(growable: false);
  }

  /// Loads the occurrence exceptions for every id in [wakePlanIds] with a
  /// single query, grouped by wake-plan id. Every requested id is present in
  /// the result, with an empty list when it has no exceptions.
  Future<Map<String, List<WakePlanOccurrenceException>>>
  fetchExceptionsForPlans(Iterable<String> wakePlanIds) async {
    final ids = wakePlanIds.toSet();
    final grouped = <String, List<WakePlanOccurrenceException>>{
      for (final id in ids) id: <WakePlanOccurrenceException>[],
    };
    if (ids.isEmpty) {
      return grouped;
    }
    final query = _database.select(_database.wakePlanOccurrenceExceptionRows)
      ..where((row) => row.wakePlanId.isIn(ids));
    final rows = await query.get();
    for (final exception
        in rows
            .map(_tryOccurrenceExceptionFromRow)
            .whereType<WakePlanOccurrenceException>()) {
      grouped[exception.wakePlanId]?.add(exception);
    }
    return grouped;
  }

  Future<void> saveOccurrenceException(WakePlanOccurrenceException exception) {
    return _database
        .into(_database.wakePlanOccurrenceExceptionRows)
        .insertOnConflictUpdate(_occurrenceExceptionCompanion(exception));
  }

  Future<void> deleteOccurrenceException({
    required String wakePlanId,
    required CalendarDay originalDay,
  }) {
    return (_database.delete(_database.wakePlanOccurrenceExceptionRows)..where(
          (row) => row.id.equals(
            WakePlanOccurrenceException.idFor(
              wakePlanId: wakePlanId,
              originalDay: originalDay,
            ),
          ),
        ))
        .go();
  }

  Future<void> saveAlarmOccurrences(Iterable<AlarmOccurrence> occurrences) {
    final incoming = occurrences.toList(growable: false);
    if (incoming.map((occurrence) => occurrence.id).toSet().length !=
        incoming.length) {
      throw ArgumentError.value(
        incoming,
        'occurrences',
        'must contain unique occurrence ids',
      );
    }
    return _database.transaction(() async {
      final persisted = await _database
          .select(_database.alarmOccurrenceRows)
          .get();
      // Indexed both ways: the occurrence table keeps its history, so
      // scanning it once per incoming occurrence gets slower over time.
      final byOccurrenceId = <String, _PersistedReservationIdentity>{};
      final byReservationId =
          <String, Map<String, _PersistedReservationIdentity>>{};
      void index(_PersistedReservationIdentity identity) {
        final previous = byOccurrenceId[identity.occurrenceId];
        if (previous != null) {
          byReservationId[previous.reservationId]?.remove(
            previous.occurrenceId,
          );
        }
        byOccurrenceId[identity.occurrenceId] = identity;
        (byReservationId[identity.reservationId] ??=
                {})[identity.occurrenceId] =
            identity;
      }

      for (final row in persisted) {
        index(_validatedPersistedIdentity(row));
      }

      final validationOrder = [...incoming]
        ..sort(
          (left, right) =>
              left.reservationGeneration.compareTo(right.reservationGeneration),
        );
      for (final occurrence in validationOrder) {
        final reservationId = occurrence.reservationId;
        final sameOccurrence = byOccurrenceId[occurrence.id];
        if (sameOccurrence != null &&
            (sameOccurrence.wakePlanId != occurrence.wakePlanId ||
                (sameOccurrence.reservationWasExplicit &&
                    sameOccurrence.reservationId != reservationId) ||
                occurrence.reservationGeneration < sameOccurrence.generation)) {
          throw StateError(
            'Alarm occurrence reservation identity is non-monotonic: '
            '${occurrence.id}',
          );
        }
        final related = (byReservationId[reservationId]?.values ?? const [])
            .where((identity) => identity.occurrenceId != occurrence.id)
            .toList(growable: false);
        if (related.any(
              (identity) => identity.wakePlanId != occurrence.wakePlanId,
            ) ||
            (related.isNotEmpty &&
                occurrence.reservationGeneration <=
                    related
                        .map((identity) => identity.generation)
                        .reduce(
                          (left, right) => left > right ? left : right,
                        ))) {
          throw StateError(
            'Alarm reservation generation does not retire its predecessor: '
            '$reservationId',
          );
        }
        index(
          _PersistedReservationIdentity(
            occurrenceId: occurrence.id,
            reservationId: reservationId,
            wakePlanId: occurrence.wakePlanId,
            generation: occurrence.reservationGeneration,
            reservationWasExplicit: true,
          ),
        );
      }

      await _database.batch((batch) {
        batch.insertAllOnConflictUpdate(
          _database.alarmOccurrenceRows,
          incoming.map(_alarmOccurrenceCompanion).toList(growable: false),
        );
      });
    });
  }

  _PersistedReservationIdentity _validatedPersistedIdentity(
    AlarmOccurrenceRow row,
  ) {
    final reservationId = row.reservationId ?? row.id;
    if (row.id.trim().isEmpty ||
        reservationId.trim().isEmpty ||
        row.wakePlanId.trim().isEmpty ||
        row.reservationGeneration < 0) {
      throw StateError(
        'Persisted alarm reservation identity is corrupt: ${row.id}',
      );
    }
    return _PersistedReservationIdentity(
      occurrenceId: row.id,
      reservationId: reservationId,
      wakePlanId: row.wakePlanId,
      generation: row.reservationGeneration,
      reservationWasExplicit: row.reservationId != null,
    );
  }

  Future<AlarmOccurrence?> fetchAlarmOccurrence(String id) async {
    final row = await (_database.select(
      _database.alarmOccurrenceRows,
    )..where((row) => row.id.equals(id))).getSingleOrNull();

    return row == null ? null : _tryAlarmOccurrenceFromRow(row);
  }

  Future<List<AlarmOccurrenceDismissalIntent>>
  fetchPendingAlarmOccurrenceDismissals() async {
    final rows =
        await (_database.select(_database.alarmOccurrenceRows)
              ..where((row) => row.dismissalRequestedAt.isNotNull())
              ..orderBy([(row) => OrderingTerm.asc(row.id)]))
            .get();

    return rows
        .map(_dismissalIntentFromRow)
        .whereType<AlarmOccurrenceDismissalIntent>()
        .toList(growable: false);
  }

  Future<AlarmOccurrenceDismissalIntent?> fetchPendingAlarmOccurrenceDismissal(
    String occurrenceId,
  ) async {
    final row =
        await (_database.select(_database.alarmOccurrenceRows)..where(
              (row) =>
                  row.id.equals(occurrenceId) &
                  row.dismissalRequestedAt.isNotNull(),
            ))
            .getSingleOrNull();
    return row == null ? null : _dismissalIntentFromRow(row);
  }

  Future<AlarmOccurrenceDismissalPreparation> prepareAlarmOccurrenceDismissal({
    required String occurrenceId,
    required String? expectedPlatformAlarmId,
    required DateTime requestedAt,
  }) {
    return _database.transaction(() async {
      final persistedRequestedAt = _sqliteDateTimePrecision(requestedAt);
      final row = await (_database.select(
        _database.alarmOccurrenceRows,
      )..where((row) => row.id.equals(occurrenceId))).getSingleOrNull();
      if (row == null) {
        return const AlarmOccurrenceDismissalPreparation.notFound();
      }

      final existingIntent = _dismissalIntentFromRow(row);
      if (existingIntent != null &&
          existingIntent.platformAlarmId == expectedPlatformAlarmId &&
          row.platformAlarmId == expectedPlatformAlarmId) {
        return AlarmOccurrenceDismissalPreparation.ready(existingIntent);
      }
      if (row.status == AlarmOccurrenceStatus.dismissed.name) {
        return const AlarmOccurrenceDismissalPreparation.alreadyDismissed();
      }
      final occurrence = _tryAlarmOccurrenceFromRow(row);
      if (occurrence == null ||
          (occurrence.status != AlarmOccurrenceStatus.scheduled &&
              occurrence.status != AlarmOccurrenceStatus.ringing) ||
          occurrence.platformAlarmId != expectedPlatformAlarmId) {
        return const AlarmOccurrenceDismissalPreparation.noLongerEligible();
      }

      await (_database.update(
        _database.alarmOccurrenceRows,
      )..where((candidate) => candidate.id.equals(occurrenceId))).write(
        AlarmOccurrenceRowsCompanion(
          dismissalRequestedAt: Value(persistedRequestedAt),
          dismissalPlatformAlarmId: Value(expectedPlatformAlarmId),
          updatedAt: Value(
            persistedRequestedAt.isAfter(row.updatedAt)
                ? persistedRequestedAt
                : row.updatedAt,
          ),
        ),
      );
      return AlarmOccurrenceDismissalPreparation.ready(
        AlarmOccurrenceDismissalIntent(
          occurrence: occurrence.copyWith(
            updatedAt: persistedRequestedAt.isAfter(row.updatedAt)
                ? persistedRequestedAt
                : row.updatedAt,
          ),
          requestedAt: persistedRequestedAt,
          platformAlarmId: expectedPlatformAlarmId,
        ),
      );
    });
  }

  DateTime _sqliteDateTimePrecision(DateTime value) {
    final wholeSeconds =
        value.microsecondsSinceEpoch ~/ Duration.microsecondsPerSecond;
    return DateTime.fromMicrosecondsSinceEpoch(
      wholeSeconds * Duration.microsecondsPerSecond,
      isUtc: value.isUtc,
    );
  }

  Future<void> completeAlarmOccurrenceDismissal({
    required AlarmOccurrenceDismissalIntent intent,
    required DateTime dismissedAt,
  }) {
    return _database.transaction(() async {
      final row = await (_database.select(
        _database.alarmOccurrenceRows,
      )..where((row) => row.id.equals(intent.occurrence.id))).getSingleOrNull();
      if (row == null) {
        throw StateError('AlarmOccurrence not found: ${intent.occurrence.id}');
      }
      if (row.dismissalRequestedAt == null) {
        if (row.status == AlarmOccurrenceStatus.dismissed.name) {
          return;
        }
        throw StateError(
          'AlarmOccurrence dismissal is not pending: ${intent.occurrence.id}',
        );
      }
      if (row.dismissalRequestedAt != intent.requestedAt ||
          row.dismissalPlatformAlarmId != intent.platformAlarmId ||
          (row.platformAlarmId != null &&
              row.platformAlarmId != intent.platformAlarmId)) {
        throw StateError(
          'AlarmOccurrence dismissal identity changed: ${intent.occurrence.id}',
        );
      }

      final firedAt = row.firedAt ?? intent.requestedAt;
      final effectiveDismissedAt = dismissedAt.isBefore(firedAt)
          ? firedAt
          : dismissedAt;
      final effectiveUpdatedAt = effectiveDismissedAt.isAfter(row.updatedAt)
          ? effectiveDismissedAt
          : row.updatedAt;
      await (_database.update(
        _database.alarmOccurrenceRows,
      )..where((candidate) => candidate.id.equals(intent.occurrence.id))).write(
        AlarmOccurrenceRowsCompanion(
          status: Value(AlarmOccurrenceStatus.dismissed.name),
          platformAlarmId: const Value(null),
          firedAt: Value(firedAt),
          dismissedAt: Value(effectiveDismissedAt),
          dismissalRequestedAt: const Value(null),
          dismissalPlatformAlarmId: const Value(null),
          updatedAt: Value(effectiveUpdatedAt),
        ),
      );
    });
  }

  Future<AlarmOccurrencePlatformMatchSnapshot>
  fetchAlarmOccurrencesByPlatformAlarmIds(Set<String> platformAlarmIds) async {
    if (platformAlarmIds.isEmpty) {
      return AlarmOccurrencePlatformMatchSnapshot(
        occurrences: const [],
        corruptPlatformAlarmIds: const {},
      );
    }
    final rows =
        await (_database.select(_database.alarmOccurrenceRows)
              ..where((row) => row.platformAlarmId.isIn(platformAlarmIds))
              ..orderBy([(row) => OrderingTerm.asc(row.id)]))
            .get();
    final occurrences = <AlarmOccurrence>[];
    final corruptPlatformAlarmIds = <String>{};
    for (final row in rows) {
      final occurrence = _tryAlarmOccurrenceFromRow(row);
      if (occurrence == null) {
        final platformAlarmId = row.platformAlarmId;
        if (platformAlarmId != null) {
          corruptPlatformAlarmIds.add(platformAlarmId);
        }
      } else {
        occurrences.add(occurrence);
      }
    }
    return AlarmOccurrencePlatformMatchSnapshot(
      occurrences: occurrences,
      corruptPlatformAlarmIds: corruptPlatformAlarmIds,
    );
  }

  Future<List<AlarmOccurrence>> fetchOccurrencesForPlan(
    String wakePlanId,
  ) async {
    final rows =
        await (_database.select(_database.alarmOccurrenceRows)
              ..where((row) => row.wakePlanId.equals(wakePlanId))
              ..orderBy([
                (row) => OrderingTerm.asc(row.scheduledAtDays),
                (row) => OrderingTerm.asc(row.scheduledAtMinutes),
              ]))
            .get();

    return rows
        .map(_tryAlarmOccurrenceFromRow)
        .whereType<AlarmOccurrence>()
        .toList(growable: false);
  }

  Future<WakePlanReconciliationSnapshot> fetchReconciliationSnapshot({
    required DateTime now,
  }) async {
    return _database.transaction(() async {
      final planRows = await (_database.select(
        _database.wakePlanRows,
      )..orderBy([(row) => OrderingTerm.asc(row.targetTimeMinutes)])).get();
      final occurrenceRows =
          await (_database.select(_database.alarmOccurrenceRows)..orderBy([
                (row) => OrderingTerm.asc(row.wakePlanId),
                (row) => OrderingTerm.asc(row.scheduledAtDays),
                (row) => OrderingTerm.asc(row.scheduledAtMinutes),
              ]))
              .get();

      final plans = <WakePlan>[];
      final corruptPlanIds = <String>{};
      final expiredOneTimePlanIds = <String>{};
      for (final row in planRows) {
        final plan = _tryWakePlanFromRow(row);
        if (plan == null) {
          corruptPlanIds.add(row.id);
        } else if (_isExpiredOneTimePlan(plan: plan, now: now)) {
          expiredOneTimePlanIds.add(plan.id);
        } else {
          plans.add(plan);
        }
      }

      final occurrences = <AlarmOccurrence>[];
      final corruptOccurrenceIds = <String>{};
      final corruptOccurrenceWakePlanIds = <String>{};
      for (final row in occurrenceRows) {
        if (expiredOneTimePlanIds.contains(row.wakePlanId)) {
          continue;
        }
        final occurrence = _tryAlarmOccurrenceFromRow(row);
        if (occurrence == null) {
          corruptOccurrenceIds.add(row.id);
          corruptOccurrenceWakePlanIds.add(row.wakePlanId);
        } else {
          occurrences.add(occurrence);
        }
      }

      return WakePlanReconciliationSnapshot(
        plans: plans,
        occurrences: occurrences,
        corruptPlanIds: corruptPlanIds,
        corruptOccurrenceIds: corruptOccurrenceIds,
        corruptOccurrenceWakePlanIds: corruptOccurrenceWakePlanIds,
      );
    });
  }

  /// Deletes occurrence rows that rang, or were to ring, more than
  /// [occurrenceHistoryRetention] ago. Only the caller knows what the platform
  /// still holds, so those identities are passed in to be kept. Rows with a
  /// pending dismissal or enable/disable, rows that cannot be read, and rows of
  /// [keepWakePlanIds] stay whatever their age.
  Future<void> pruneOccurrenceHistory({
    required DateTime now,
    required Set<String> keepOccurrenceIds,
    required Set<String> keepReservationIds,
    required Set<String> keepPlatformAlarmIds,
    required Set<String> keepWakePlanIds,
  }) {
    final cutoffDay = CalendarDay.fromDateTime(
      now.subtract(occurrenceHistoryRetention),
    ).daysSinceUnixEpoch;
    return _database.transaction(() async {
      final rows =
          await (_database.select(_database.alarmOccurrenceRows)..where(
                (row) =>
                    row.scheduledAtDays.isSmallerThanValue(cutoffDay) &
                    row.dismissalRequestedAt.isNull(),
              ))
              .get();
      final expiredIds = <String>[
        for (final row in rows)
          if (!keepOccurrenceIds.contains(row.id) &&
              !keepReservationIds.contains(row.reservationId ?? row.id) &&
              !keepPlatformAlarmIds.contains(row.platformAlarmId) &&
              !keepWakePlanIds.contains(row.wakePlanId) &&
              _isPrunable(_tryAlarmOccurrenceFromRow(row)))
            row.id,
      ];
      await _database.batch((batch) {
        for (final id in expiredIds) {
          batch.deleteWhere(
            _database.alarmOccurrenceRows,
            (row) => row.id.equals(id),
          );
        }
      });
    });
  }

  bool _isPrunable(AlarmOccurrence? occurrence) {
    return switch (occurrence?.status) {
      // A row still marked scheduled or ringing this long after its time is
      // history too: not every platform reports that an alarm was stopped.
      AlarmOccurrenceStatus.scheduled ||
      AlarmOccurrenceStatus.ringing ||
      AlarmOccurrenceStatus.dismissed ||
      AlarmOccurrenceStatus.missed ||
      AlarmOccurrenceStatus.userDisabled ||
      AlarmOccurrenceStatus.expired ||
      AlarmOccurrenceStatus.cancelled ||
      AlarmOccurrenceStatus.failed => true,
      AlarmOccurrenceStatus.userDisablePending ||
      AlarmOccurrenceStatus.userEnablePending ||
      AlarmOccurrenceStatus.unknownPersisted ||
      null => false,
    };
  }

  Future<List<AlarmOccurrence>> fetchOccurrencesForCalendarRange({
    required CalendarDay start,
    required CalendarDay end,
  }) async {
    if (end.compareTo(start) < 0) {
      throw ArgumentError.value(end, 'end', 'must not be before start');
    }

    final rows =
        await (_database.select(_database.alarmOccurrenceRows)
              ..where(
                (row) =>
                    row.scheduledAtDays.isBiggerOrEqualValue(
                      start.daysSinceUnixEpoch,
                    ) &
                    row.scheduledAtDays.isSmallerOrEqualValue(
                      end.daysSinceUnixEpoch,
                    ),
              )
              ..orderBy([
                (row) => OrderingTerm.asc(row.scheduledAtDays),
                (row) => OrderingTerm.asc(row.scheduledAtMinutes),
              ]))
            .get();

    return rows
        .map(_tryAlarmOccurrenceFromRow)
        .whereType<AlarmOccurrence>()
        .toList(growable: false);
  }

  Future<List<AlarmOccurrence>> fetchReservedOccurrencesForPlan(
    String wakePlanId,
  ) async {
    final rows =
        await (_database.select(_database.alarmOccurrenceRows)
              ..where((row) => row.wakePlanId.equals(wakePlanId))
              ..orderBy([
                (row) => OrderingTerm.asc(row.scheduledAtDays),
                (row) => OrderingTerm.asc(row.scheduledAtMinutes),
              ]))
            .get();

    return rows
        .map(_tryAlarmOccurrenceFromRow)
        .whereType<AlarmOccurrence>()
        .where(
          (occurrence) => switch (occurrence.status) {
            AlarmOccurrenceStatus.scheduled ||
            AlarmOccurrenceStatus.ringing => occurrence.hasNativeReservation,
            AlarmOccurrenceStatus.userDisablePending ||
            AlarmOccurrenceStatus.userEnablePending ||
            AlarmOccurrenceStatus.unknownPersisted => true,
            _ => false,
          },
        )
        .toList(growable: false);
  }

  Future<void> updateOccurrencePlatformAlarmId({
    required String occurrenceId,
    required String? platformAlarmId,
    required DateTime updatedAt,
  }) async {
    if (platformAlarmId != null && platformAlarmId.trim().isEmpty) {
      throw ArgumentError.value(
        platformAlarmId,
        'platformAlarmId',
        'must be null or non-blank',
      );
    }

    final rowsUpdated =
        await (_database.update(
          _database.alarmOccurrenceRows,
        )..where((row) => row.id.equals(occurrenceId))).write(
          AlarmOccurrenceRowsCompanion(
            platformAlarmId: Value(platformAlarmId),
            updatedAt: Value(updatedAt),
          ),
        );
    if (rowsUpdated == 0) {
      throw StateError('AlarmOccurrence not found: $occurrenceId');
    }
  }

  Future<void> saveAppSettings(AppSettings settings) {
    return _database
        .into(_database.appSettingsRows)
        .insertOnConflictUpdate(_appSettingsCompanion(settings));
  }

  Future<AppSettings?> fetchAppSettings() async {
    final row = await (_database.select(
      _database.appSettingsRows,
    )..where((row) => row.id.equals(_appSettingsId))).getSingleOrNull();

    return row == null ? null : _tryAppSettingsFromRow(row);
  }

  Future<AppSettings> fetchEffectiveAppSettings() async {
    return await fetchAppSettings() ?? AppSettings.initial();
  }

  bool _isExpiredOneTimePlan({required WakePlan plan, required DateTime now}) {
    if (plan.repeatRule.type != RepeatType.oneTime) {
      return false;
    }
    final oneTimeDate = plan.repeatRule.oneTimeDate;
    if (oneTimeDate == null) {
      return false;
    }

    final finalAlarmAt = plan.targetInstant(oneTimeDate);
    return !now.isBefore(finalAlarmAt.add(oneTimeHistoryRetention));
  }

  bool _planIntersectsRange(WakePlan plan, CalendarDay start, CalendarDay end) {
    switch (plan.repeatRule.type) {
      case RepeatType.oneTime:
        final oneTimeDate = plan.repeatRule.oneTimeDate;
        return oneTimeDate != null &&
            oneTimeDate.compareTo(start) >= 0 &&
            oneTimeDate.compareTo(end) <= 0;
      case RepeatType.weekly:
        for (var day = start; day.compareTo(end) <= 0; day = day.addDays(1)) {
          if (plan.repeatRule.includes(day)) {
            return true;
          }
        }
        return false;
    }
  }

  WakePlanRowsCompanion _wakePlanCompanion(WakePlan plan) {
    return WakePlanRowsCompanion.insert(
      id: plan.id,
      title: plan.title,
      targetTimeMinutes: plan.targetTime.minutesSinceMidnight,
      startOffsetMinutes: plan.startOffset.inMinutes,
      intervalMinutes: plan.interval.inMinutes,
      repeatType: plan.repeatRule.type.name,
      oneTimeDateDays: Value(plan.repeatRule.oneTimeDate?.daysSinceUnixEpoch),
      weekdaysMask: Value(_encodeWeekdays(plan.repeatRule.weekdays)),
      isEnabled: plan.isEnabled,
      status: plan.status.name,
      skipHolidays: Value(plan.skipHolidays),
      repeatUntilDays: Value(plan.repeatRule.until?.daysSinceUnixEpoch),
      soundId: plan.soundId,
      vibrationEnabled: plan.vibrationEnabled,
      createdAt: plan.createdAt,
      updatedAt: plan.updatedAt,
      timeZoneId: Value(plan.timeZoneId),
    );
  }

  WakePlan _wakePlanFromRow(WakePlanRow row) {
    return WakePlan(
      id: row.id,
      title: row.title,
      targetTime: TimeOfDayMinutes.fromMinutesSinceMidnight(
        row.targetTimeMinutes,
      ),
      startOffset: Duration(minutes: row.startOffsetMinutes),
      interval: Duration(minutes: row.intervalMinutes),
      repeatRule: _repeatRuleFromRow(row),
      isEnabled: row.isEnabled,
      status: WakePlanStatus.values.byName(row.status),
      skipHolidays: row.skipHolidays,
      soundId: row.soundId,
      vibrationEnabled: row.vibrationEnabled,
      createdAt: row.createdAt,
      updatedAt: row.updatedAt,
      timeZoneId: row.timeZoneId,
    );
  }

  WakePlan? _tryWakePlanFromRow(WakePlanRow row) {
    try {
      return _wakePlanFromRow(row);
    } on StateError {
      return null;
    } on RangeError {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  RepeatRule _repeatRuleFromRow(WakePlanRow row) {
    final repeatType = RepeatType.values.byName(row.repeatType);
    return switch (repeatType) {
      RepeatType.oneTime => RepeatRule.oneTime(
        _requiredCalendarDayFromEpochDays(
          row.oneTimeDateDays,
          row.id,
          'oneTimeDateDays',
        ),
      ),
      RepeatType.weekly => RepeatRule.weekly(
        _requiredWeekdaysFromMask(row.weekdaysMask, row.id),
        until: _calendarDayFromEpochDays(row.repeatUntilDays),
      ),
    };
  }

  AlarmOccurrenceRowsCompanion _alarmOccurrenceCompanion(
    AlarmOccurrence occurrence,
  ) {
    return AlarmOccurrenceRowsCompanion.insert(
      id: occurrence.id,
      wakePlanId: occurrence.wakePlanId,
      scheduledAtDays: occurrence.scheduledAt.day.daysSinceUnixEpoch,
      scheduledAtMinutes: occurrence.scheduledAt.time.minutesSinceMidnight,
      status: occurrence.status.name,
      platformAlarmId: Value(occurrence.platformAlarmId),
      firedAt: Value(occurrence.firedAt),
      dismissedAt: Value(occurrence.dismissedAt),
      failureReason: Value(occurrence.failureReason),
      reservationId: Value(occurrence.reservationId),
      reservationGeneration: Value(occurrence.reservationGeneration),
      createdAt: occurrence.createdAt,
      updatedAt: occurrence.updatedAt,
    );
  }

  AlarmOccurrence _alarmOccurrenceFromRow(AlarmOccurrenceRow row) {
    return AlarmOccurrence(
      id: row.id,
      wakePlanId: row.wakePlanId,
      scheduledAt: DateMinute(
        day: _calendarDayFromEpochDays(row.scheduledAtDays)!,
        time: TimeOfDayMinutes.fromMinutesSinceMidnight(row.scheduledAtMinutes),
      ),
      status: _decodeAlarmOccurrenceStatus(row.status),
      platformAlarmId: row.platformAlarmId,
      firedAt: row.firedAt,
      dismissedAt: row.dismissedAt,
      failureReason: row.failureReason,
      reservationId: row.reservationId ?? row.id,
      reservationGeneration: row.reservationGeneration,
      createdAt: row.createdAt,
      updatedAt: row.updatedAt,
    );
  }

  AlarmOccurrence? _tryAlarmOccurrenceFromRow(AlarmOccurrenceRow row) {
    try {
      return _alarmOccurrenceFromRow(row);
    } on StateError {
      return null;
    } on RangeError {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  AlarmOccurrenceDismissalIntent? _dismissalIntentFromRow(
    AlarmOccurrenceRow row,
  ) {
    final requestedAt = row.dismissalRequestedAt;
    final occurrence = _tryAlarmOccurrenceFromRow(row);
    if (requestedAt == null || occurrence == null) {
      return null;
    }
    return AlarmOccurrenceDismissalIntent(
      occurrence: occurrence,
      requestedAt: requestedAt,
      platformAlarmId: row.dismissalPlatformAlarmId,
    );
  }

  AlarmOccurrenceStatus _decodeAlarmOccurrenceStatus(String value) {
    for (final status in AlarmOccurrenceStatus.values) {
      if (status.name == value) {
        return status;
      }
    }
    return AlarmOccurrenceStatus.unknownPersisted;
  }

  WakePlanOccurrenceExceptionRowsCompanion _occurrenceExceptionCompanion(
    WakePlanOccurrenceException exception,
  ) {
    return WakePlanOccurrenceExceptionRowsCompanion.insert(
      id: exception.id,
      wakePlanId: exception.wakePlanId,
      originalDayDays: exception.originalDay.daysSinceUnixEpoch,
      type: exception.type.name,
      movedToDayDays: Value(exception.movedToDay?.daysSinceUnixEpoch),
      movedToTargetTimeMinutes: Value(
        exception.movedToTargetTime?.minutesSinceMidnight,
      ),
      createdAt: exception.createdAt,
      updatedAt: exception.updatedAt,
    );
  }

  WakePlanOccurrenceException _occurrenceExceptionFromRow(
    WakePlanOccurrenceExceptionRow row,
  ) {
    return WakePlanOccurrenceException(
      wakePlanId: row.wakePlanId,
      originalDay: _requiredCalendarDayFromEpochDays(
        row.originalDayDays,
        row.wakePlanId,
        'originalDayDays',
      ),
      type: WakePlanOccurrenceExceptionType.values.byName(row.type),
      movedToDay: _calendarDayFromEpochDays(row.movedToDayDays),
      movedToTargetTime: row.movedToTargetTimeMinutes == null
          ? null
          : TimeOfDayMinutes.fromMinutesSinceMidnight(
              row.movedToTargetTimeMinutes!,
            ),
      createdAt: row.createdAt,
      updatedAt: row.updatedAt,
    );
  }

  WakePlanOccurrenceException? _tryOccurrenceExceptionFromRow(
    WakePlanOccurrenceExceptionRow row,
  ) {
    try {
      return _occurrenceExceptionFromRow(row);
    } on StateError {
      return null;
    } on RangeError {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  AppSettingsRowsCompanion _appSettingsCompanion(AppSettings settings) {
    return AppSettingsRowsCompanion.insert(
      id: const Value(_appSettingsId),
      defaultStartOffsetMinutes: settings.defaultStartOffset.inMinutes,
      defaultIntervalMinutes: settings.defaultInterval.inMinutes,
      defaultSoundId: settings.defaultSoundId,
      defaultVibrationEnabled: settings.defaultVibrationEnabled,
      defaultRepeatType: settings.defaultRepeatType.name,
      defaultTargetTimeMinutes: Value(
        settings.defaultTargetTime?.minutesSinceMidnight,
      ),
      holidayRegion: Value(encodeHolidayRegions(settings.holidayRegions)),
    );
  }

  AppSettings _appSettingsFromRow(AppSettingsRow row) {
    return AppSettings(
      defaultStartOffset: Duration(minutes: row.defaultStartOffsetMinutes),
      defaultInterval: Duration(minutes: row.defaultIntervalMinutes),
      defaultSoundId: row.defaultSoundId,
      defaultVibrationEnabled: row.defaultVibrationEnabled,
      defaultRepeatType: RepeatType.values.byName(row.defaultRepeatType),
      defaultTargetTime: row.defaultTargetTimeMinutes == null
          ? null
          : TimeOfDayMinutes.fromMinutesSinceMidnight(
              row.defaultTargetTimeMinutes!,
            ),
      holidayRegions: decodeHolidayRegions(row.holidayRegion),
    );
  }

  AppSettings? _tryAppSettingsFromRow(AppSettingsRow row) {
    try {
      return _appSettingsFromRow(row);
    } on StateError {
      return null;
    } on RangeError {
      return null;
    } on ArgumentError {
      return null;
    }
  }

  CalendarDay? _calendarDayFromEpochDays(int? days) {
    if (days == null) {
      return null;
    }

    return CalendarDay.fromDateTime(
      DateTime.utc(1970).add(Duration(days: days)),
    );
  }

  CalendarDay _requiredCalendarDayFromEpochDays(
    int? days,
    String wakePlanId,
    String fieldName,
  ) {
    final day = _calendarDayFromEpochDays(days);
    if (day == null) {
      throw StateError('Malformed WakePlan $wakePlanId: missing $fieldName');
    }

    return day;
  }

  int? _encodeWeekdays(Set<Weekday> weekdays) {
    if (weekdays.isEmpty) {
      return null;
    }

    var mask = 0;
    for (final weekday in weekdays) {
      mask |= 1 << (weekday.dateTimeValue - 1);
    }
    return mask;
  }

  Set<Weekday> _decodeWeekdays(int mask) {
    return Weekday.values
        .where((weekday) => mask & (1 << (weekday.dateTimeValue - 1)) != 0)
        .toSet();
  }

  Set<Weekday> _requiredWeekdaysFromMask(int? mask, String wakePlanId) {
    if (mask == null) {
      throw StateError('Malformed WakePlan $wakePlanId: missing weekdaysMask');
    }

    final weekdays = _decodeWeekdays(mask);
    if (weekdays.isEmpty) {
      throw StateError('Malformed WakePlan $wakePlanId: empty weekdaysMask');
    }

    return weekdays;
  }
}
