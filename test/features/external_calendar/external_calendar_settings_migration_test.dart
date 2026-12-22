import 'package:calarm/features/external_calendar/data/external_calendar_settings_repository.dart';
import 'package:calarm/features/external_calendar/domain/external_calendar.dart';
import 'package:calarm/features/wake_plan/data/wake_plan_data.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  test('a version 5 database gains the settings table', () async {
    final raw = sqlite3.openInMemory();
    final before = WakePlanDatabase(
      NativeDatabase.opened(raw, closeUnderlyingOnClose: false),
    );
    await before.customSelect('SELECT 1').get();
    await before.close();
    raw
      ..execute('DROP TABLE external_calendar_settings_rows')
      ..execute('PRAGMA user_version = 5');

    final after = WakePlanDatabase(NativeDatabase.opened(raw));
    addTearDown(after.close);
    final repository = ExternalCalendarSettingsRepository(after);
    expect((await repository.fetch()).isEnabled, isFalse);
    await repository.save(const ExternalCalendarSettings(isEnabled: true));
    expect((await repository.fetch()).isEnabled, isTrue);
  });
}
