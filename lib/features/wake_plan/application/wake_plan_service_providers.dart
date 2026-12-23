import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/bootstrap/app_bootstrap.dart';
import '../../../core/platform/device_time_zone.dart';
import '../data/wake_plan_data.dart';
import 'holiday_set_provider.dart';
import 'wake_plan_service.dart';

final wakePlanClockProvider = Provider<DateTime Function()>((ref) {
  return DateTime.now;
});

final deviceTimeZoneIdProvider = Provider<DeviceTimeZoneId>((ref) {
  return readDeviceTimeZoneId;
});

final wakePlanMutationCoordinatorProvider =
    Provider<WakePlanMutationCoordinator>((ref) {
      return WakePlanMutationCoordinator();
    });

final wakePlanServiceProvider = FutureProvider<WakePlanService>((ref) async {
  // AlarmKit cannot top itself up while the app is closed, so iOS reserves
  // further ahead and warns before that runs out.
  final isIos = defaultTargetPlatform == TargetPlatform.iOS;
  return WakePlanService(
    rollingScheduleDays: isIos ? 28 : 7,
    coverageNoticeLead: isIos ? const Duration(days: 3) : null,
    repository: await ref.watch(appWakePlanRepositoryProvider.future),
    nativeAlarmGateway: ref.watch(appNativeAlarmGatewayProvider),
    clock: ref.watch(wakePlanClockProvider),
    deviceTimeZoneId: ref.watch(deviceTimeZoneIdProvider),
    // Read (not watch): resolves the current holiday set fresh on every
    // scheduling operation without making wakePlanServiceProvider itself
    // rebuild (and discard in-flight service state) whenever the holiday
    // set changes in the background.
    holidaysSnapshot: () =>
        ref.read(activeHolidaySetProvider).value ?? const {},
    coordinator: ref.watch(wakePlanMutationCoordinatorProvider),
  );
});
