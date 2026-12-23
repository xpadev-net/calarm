package dev.xpa.calarm

import android.app.AlarmManager
import android.content.Context
import android.os.Build
import android.util.Log

/**
 * How many stored alarms are registered with AlarmManager at once, nearest first. Android
 * allows 500 per app; the rest of that is room for an alarm registered just before the
 * furthest one is cancelled. Lowered by tests.
 */
internal var armedAlarmWindow = 400

/**
 * Makes AlarmManager hold exactly the nearest [armedAlarmWindow] stored alarms. Without
 * [rearm] only those missing are registered; boot and app start register them all again.
 * A due alarm that is missing fires at once, except [delivering], which is being handled.
 */
internal fun syncArmedAlarms(
    storageContext: Context,
    serviceContext: Context,
    rearm: Boolean = false,
    delivering: String? = null,
    arm: ((AlarmRequest) -> Unit)? = null,
) = AndroidAlarmMutationTransaction.run {
    val appContext = serviceContext.applicationContext
    val alarmManager = appContext.getSystemService(AlarmManager::class.java)
    val pending = pendingAlarms(AlarmStore(storageContext))
    pending.drop(armedAlarmWindow).forEach { disarm(appContext, alarmManager, it) }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !alarmManager.canScheduleExactAlarms()) {
        return@run
    }
    val authorities by lazy {
        try {
            ReservationAuthorityStore(storageContext).load().reservations
        } catch (_: Exception) {
            emptyMap()
        }
    }
    pending.take(armedAlarmWindow).forEach { request ->
        if (request.platformAlarmId == delivering) return@forEach
        val registered =
            AlarmIntents.existingReceiver(appContext, request.platformAlarmId) != null
        if (registered && !rearm) return@forEach
        // A cancel that could not remove its row must not ring again.
        val authority = authorities[request.reservationId]
        if (
            authority?.state == ReservationAuthorityState.RETIRED &&
            authority.reservationGeneration == request.reservationGeneration &&
            authority.occurrenceId == request.occurrenceId
        ) return@forEach
        try {
            if (arm != null) {
                arm(request)
            } else {
                alarmManager.setAlarmClock(
                    AlarmManager.AlarmClockInfo(
                        request.scheduledAtMillis,
                        AlarmIntents.showIntent(appContext, request.platformAlarmId),
                    ),
                    AlarmIntents.receiver(appContext, request.platformAlarmId),
                )
            }
        } catch (error: RuntimeException) {
            Log.w(TAG, "Failed to register a stored alarm: ${request.platformAlarmId}", error)
            // The PendingIntent marks what is registered, so that this is retried.
            if (!registered) disarm(appContext, alarmManager, request)
        }
    }
}

/** The stored alarms that are not registered with AlarmManager yet. */
internal fun alarmIdsBeyondWindow(store: AlarmStore): Set<String> =
    pendingAlarms(store).drop(armedAlarmWindow).mapTo(mutableSetOf()) { it.platformAlarmId }

/** Alarms still to be delivered, nearest first, including ones that are due. */
private fun pendingAlarms(store: AlarmStore): List<AlarmRequest> {
    val oldest = System.currentTimeMillis() - MISSED_ALARM_CATCH_UP_WINDOW_MILLIS
    return store.rows()
        .filter { it.state == AlarmState.SCHEDULED && it.scheduledAtMillis >= oldest }
        .sortedWith(
            compareBy<AlarmRequest> { it.scheduledAtMillis }.thenBy { it.platformAlarmId },
        )
}

private fun disarm(context: Context, alarmManager: AlarmManager, request: AlarmRequest) {
    val receiver = AlarmIntents.existingReceiver(context, request.platformAlarmId) ?: return
    try {
        alarmManager.cancel(receiver)
        receiver.cancel()
    } catch (error: RuntimeException) {
        Log.w(TAG, "Failed to cancel a stored alarm: ${request.platformAlarmId}", error)
    }
}

private const val TAG = "CalarmAlarmWindow"
