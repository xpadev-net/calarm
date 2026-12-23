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
  // Reservations are not topped up while the app is closed, so they reach four
  // weeks ahead and the user is warned before they run out.
  return WakePlanService(
    rollingScheduleDays: 28,
    coverageNoticeLead: const Duration(days: 3),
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
