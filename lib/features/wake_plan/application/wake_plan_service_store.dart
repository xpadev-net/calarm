import '../../../core/time/time.dart';
import '../data/wake_plan_data.dart';
import '../domain/wake_plan_domain.dart';

abstract class WakePlanServiceStore {
  /// Runs [action] so that the writes it makes persist together or not at all.
  Future<T> transaction<T>(Future<T> Function() action);

  Future<WakePlan?> fetchWakePlan(String id);

  Future<WakePlanReconciliationSnapshot> fetchReconciliationSnapshot({
    required DateTime now,
  });

  Future<AlarmOccurrencePlatformMatchSnapshot>
  fetchAlarmOccurrencesByPlatformAlarmIds(Set<String> platformAlarmIds);

  Future<void> saveWakePlan(WakePlan plan);

  Future<void> pruneOccurrenceHistory({
    required DateTime now,
    required Set<String> keepOccurrenceIds,
    required Set<String> keepReservationIds,
    required Set<String> keepPlatformAlarmIds,
    required Set<String> keepWakePlanIds,
  });

  Future<void> softDeleteWakePlan({
    required String id,
    required DateTime updatedAt,
  });

  Future<void> saveAlarmOccurrences(Iterable<AlarmOccurrence> occurrences);

  Future<List<AlarmOccurrence>> fetchOccurrencesForPlan(String wakePlanId);

  Future<List<AlarmOccurrence>> fetchReservedOccurrencesForPlan(
    String wakePlanId,
  );

  Future<List<WakePlanOccurrenceException>> fetchExceptionsForPlan(
    String wakePlanId,
  );

  Future<void> saveOccurrenceException(WakePlanOccurrenceException exception);

  Future<void> deleteOccurrenceException({
    required String wakePlanId,
    required CalendarDay originalDay,
  });
}

class WakePlanRepositoryServiceStore implements WakePlanServiceStore {
  WakePlanRepositoryServiceStore(this._repository);

  final WakePlanRepository _repository;

  @override
  Future<T> transaction<T>(Future<T> Function() action) {
    return _repository.transaction(action);
  }

  @override
  Future<WakePlan?> fetchWakePlan(String id) {
    return _repository.fetchWakePlan(id);
  }

  @override
  Future<WakePlanReconciliationSnapshot> fetchReconciliationSnapshot({
    required DateTime now,
  }) {
    return _repository.fetchReconciliationSnapshot(now: now);
  }

  @override
  Future<AlarmOccurrencePlatformMatchSnapshot>
  fetchAlarmOccurrencesByPlatformAlarmIds(Set<String> platformAlarmIds) {
    return _repository.fetchAlarmOccurrencesByPlatformAlarmIds(
      platformAlarmIds,
    );
  }

  @override
  Future<void> pruneOccurrenceHistory({
    required DateTime now,
    required Set<String> keepOccurrenceIds,
    required Set<String> keepReservationIds,
    required Set<String> keepPlatformAlarmIds,
    required Set<String> keepWakePlanIds,
  }) {
    return _repository.pruneOccurrenceHistory(
      now: now,
      keepOccurrenceIds: keepOccurrenceIds,
      keepReservationIds: keepReservationIds,
      keepPlatformAlarmIds: keepPlatformAlarmIds,
      keepWakePlanIds: keepWakePlanIds,
    );
  }

  @override
  Future<void> saveWakePlan(WakePlan plan) {
    return _repository.saveWakePlan(plan);
  }

  @override
  Future<void> softDeleteWakePlan({
    required String id,
    required DateTime updatedAt,
  }) {
    return _repository.softDeleteWakePlan(id: id, updatedAt: updatedAt);
  }

  @override
  Future<void> saveAlarmOccurrences(Iterable<AlarmOccurrence> occurrences) {
    return _repository.saveAlarmOccurrences(occurrences);
  }

  @override
  Future<List<AlarmOccurrence>> fetchOccurrencesForPlan(String wakePlanId) {
    return _repository.fetchOccurrencesForPlan(wakePlanId);
  }

  @override
  Future<List<AlarmOccurrence>> fetchReservedOccurrencesForPlan(
    String wakePlanId,
  ) {
    return _repository.fetchReservedOccurrencesForPlan(wakePlanId);
  }

  @override
  Future<List<WakePlanOccurrenceException>> fetchExceptionsForPlan(
    String wakePlanId,
  ) {
    return _repository.fetchExceptionsForPlan(wakePlanId);
  }

  @override
  Future<void> saveOccurrenceException(WakePlanOccurrenceException exception) {
    return _repository.saveOccurrenceException(exception);
  }

  @override
  Future<void> deleteOccurrenceException({
    required String wakePlanId,
    required CalendarDay originalDay,
  }) {
    return _repository.deleteOccurrenceException(
      wakePlanId: wakePlanId,
      originalDay: originalDay,
    );
  }
}
