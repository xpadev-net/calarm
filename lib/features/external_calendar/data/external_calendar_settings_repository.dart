import 'dart:convert';

import 'package:drift/drift.dart';

import '../../wake_plan/data/wake_plan_data.dart';
import '../domain/external_calendar.dart';

class ExternalCalendarSettingsRepository {
  const ExternalCalendarSettingsRepository(this._database);

  static const _rowId = 1;

  final WakePlanDatabase _database;

  Future<ExternalCalendarSettings> fetch() async {
    final row = await (_database.select(
      _database.externalCalendarSettingsRows,
    )..where((row) => row.id.equals(_rowId))).getSingleOrNull();
    if (row == null) {
      return const ExternalCalendarSettings();
    }
    final ids = row.selectedCalendarIds;
    return ExternalCalendarSettings(
      isEnabled: row.isEnabled,
      selectedCalendarIds: ids == null
          ? null
          : (jsonDecode(ids) as List<Object?>).cast<String>().toSet(),
    );
  }

  Future<void> save(ExternalCalendarSettings settings) async {
    final ids = settings.selectedCalendarIds;
    await _database
        .into(_database.externalCalendarSettingsRows)
        .insertOnConflictUpdate(
          ExternalCalendarSettingsRowsCompanion.insert(
            id: const Value(_rowId),
            isEnabled: settings.isEnabled,
            selectedCalendarIds: Value(
              ids == null ? null : jsonEncode(ids.toList()),
            ),
          ),
        );
  }
}
