import 'dart:ui' as ui;

import 'package:calarm/features/settings/application/holiday_region_locale_detector.dart';
import 'package:calarm/features/wake_plan/domain/wake_plan_domain.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('detectDefaultHolidayRegions', () {
    test('maps a supported locale country code to its region', () {
      expect(
        detectDefaultHolidayRegions(locales: const [ui.Locale('ja', 'JP')]),
        {HolidayRegion.japan},
      );
    });

    test('ignores locales without a supported country code', () {
      expect(
        detectDefaultHolidayRegions(
          locales: const [
            ui.Locale('en', 'US'),
            ui.Locale('fr'),
            ui.Locale('de', 'DE'),
          ],
        ),
        isEmpty,
      );
    });

    test('collapses repeated locales into one region', () {
      expect(
        detectDefaultHolidayRegions(
          locales: const [
            ui.Locale('ja', 'JP'),
            ui.Locale('en', 'JP'),
            ui.Locale('en', 'US'),
          ],
        ),
        {HolidayRegion.japan},
      );
    });

    test('returns an empty set for an empty locale list', () {
      expect(detectDefaultHolidayRegions(locales: const []), isEmpty);
    });

    testWidgets('falls back to the device locales when none are passed', (
      tester,
    ) async {
      addTearDown(tester.platformDispatcher.clearLocalesTestValue);

      tester.platformDispatcher.localesTestValue = const [
        ui.Locale('ja', 'JP'),
      ];
      expect(detectDefaultHolidayRegions(), {HolidayRegion.japan});

      tester.platformDispatcher.localesTestValue = const [
        ui.Locale('en', 'US'),
      ];
      expect(detectDefaultHolidayRegions(), isEmpty);
    });
  });
}
