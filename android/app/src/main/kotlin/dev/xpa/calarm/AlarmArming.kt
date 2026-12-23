package dev.xpa.calarm

import android.app.AlarmManager
import android.content.Context

/** Whether AlarmManager refused because the app holds as many alarms as Android allows. */
internal fun Throwable.isAlarmLimit(): Boolean =
    this is IllegalStateException &&
        message?.contains("Maximum limit of concurrent alarms") == true

/**
 * Registers [request] with AlarmManager. Android counts the limit before it replaces an
 * alarm with the same PendingIntent, so at the limit the old entry is cancelled first.
 */
internal fun armAlarmClock(context: Context, alarmManager: AlarmManager, request: AlarmRequest) {
    val receiver = AlarmIntents.receiver(context, request.platformAlarmId)
    val info = AlarmManager.AlarmClockInfo(
        request.scheduledAtMillis,
        AlarmIntents.showIntent(context, request.platformAlarmId),
    )
    try {
        alarmManager.setAlarmClock(info, receiver)
    } catch (error: IllegalStateException) {
        if (!error.isAlarmLimit()) throw error
        alarmManager.cancel(receiver)
        alarmManager.setAlarmClock(info, receiver)
    }
}
