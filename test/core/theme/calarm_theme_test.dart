import 'dart:math' as math;

import 'package:calarm/app.dart';
import 'package:calarm/core/bootstrap/app_bootstrap.dart';
import 'package:calarm/core/platform/fake_native_alarm_gateway.dart';
import 'package:calarm/core/theme/calarm_theme.dart';
import 'package:calarm/features/settings/presentation/alarm_permission_gate.dart';
import 'package:calarm/features/week_calendar/presentation/week_calendar_format.dart';
import 'package:calarm/features/week_calendar/presentation/week_calendar_placeholder.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('app follows the system brightness while running', (
    tester,
  ) async {
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appNativeAlarmGatewayProvider.overrideWith(
            (ref) => FakeNativeAlarmGateway(),
          ),
        ],
        child: const CalarmApp(),
      ),
    );
    await tester.pumpAndSettle();

    ColorScheme currentScheme() => Theme.of(
      tester.element(find.byType(WeekCalendarPlaceholder)),
    ).colorScheme;
    expect(currentScheme(), calarmLightTheme.colorScheme);

    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pumpAndSettle();

    expect(currentScheme(), calarmDarkTheme.colorScheme);
    expect(currentScheme().surface, CalarmPalette.navy);
  });

  testWidgets('permission gate only styles the status bar', (tester) async {
    for (final (theme, iconBrightness) in [
      (calarmLightTheme, Brightness.dark),
      (calarmDarkTheme, Brightness.light),
    ]) {
      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey(theme.brightness),
          theme: theme,
          home: AlarmPermissionGate(
            state: null,
            onRequestPermission: () async {},
            onRetry: () async {},
          ),
        ),
      );
      final style = tester
          .widget<AnnotatedRegion<SystemUiOverlayStyle>>(
            find.byType(AnnotatedRegion<SystemUiOverlayStyle>),
          )
          .value;
      expect(style.statusBarIconBrightness, iconBrightness);
      expect(style.systemNavigationBarColor, isNull);
    }
  });

  for (final theme in [calarmLightTheme, calarmDarkTheme]) {
    final scheme = theme.colorScheme;

    test('${scheme.brightness.name} text colors meet WCAG AA contrast', () {
      final saturday = weekCalendarDateHeaderDayKindColor(
        WeekCalendarDateHeaderDayKind.saturday,
        scheme.brightness,
      )!;
      final sunday = weekCalendarDateHeaderDayKindColor(
        WeekCalendarDateHeaderDayKind.sundayOrHoliday,
        scheme.brightness,
      )!;
      final pairs = <String, (Color, Color)>{
        'primary': (scheme.onPrimary, scheme.primary),
        'primaryContainer': (
          scheme.onPrimaryContainer,
          scheme.primaryContainer,
        ),
        'secondaryContainer': (
          scheme.onSecondaryContainer,
          scheme.secondaryContainer,
        ),
        'tertiaryContainer': (
          scheme.onTertiaryContainer,
          scheme.tertiaryContainer,
        ),
        'error': (scheme.onError, scheme.error),
        'errorContainer': (scheme.onErrorContainer, scheme.errorContainer),
        'inverseSurface': (scheme.onInverseSurface, scheme.inverseSurface),
        'surface': (scheme.onSurface, scheme.surface),
        'muted on panel': (scheme.onSurfaceVariant, scheme.surfaceContainer),
        'error on panel': (scheme.error, scheme.surfaceContainer),
        'saturday': (saturday, scheme.surface),
        'sunday': (sunday, scheme.surface),
      };
      for (final MapEntry(:key, value: (foreground, background))
          in pairs.entries) {
        expect(
          _contrast(foreground, background),
          greaterThanOrEqualTo(4.5),
          reason: key,
        );
      }
    });
  }
}

double _contrast(Color a, Color b) {
  final first = a.computeLuminance();
  final second = b.computeLuminance();
  return (math.max(first, second) + 0.05) / (math.min(first, second) + 0.05);
}
