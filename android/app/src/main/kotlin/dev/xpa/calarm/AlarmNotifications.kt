package dev.xpa.calarm

import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import android.os.Build
import java.text.DateFormat
import java.util.Date

internal object AlarmNotifications {
    /** startForeground rejects 0, which a hash code can be. */
    fun id(platformAlarmId: String): Int = platformAlarmId.hashCode().takeIf { it != 0 } ?: 1

    fun build(
        context: Context,
        platformAlarmId: String,
        request: AlarmRequest,
        nextAlarm: AlarmRequest?,
    ): Notification {
        ensureChannel(context)
        val stopIntent = AlarmIntents.stopActivity(context, platformAlarmId)
        val timeFormat = DateFormat.getTimeInstance(DateFormat.SHORT)
        val scheduledTime = timeFormat.format(Date(request.scheduledAtMillis))
        val targetTime = timeFormat.format(Date(request.targetAtMillis))
        val privateText = buildString {
            append("Scheduled: $scheduledTime\nWake target: $targetTime")
            request.positionLabel()?.let { append("\n$it") }
            nextAlarm?.let {
                append("\nNext alarm: ${timeFormat.format(Date(it.scheduledAtMillis))}")
            }
        }
        val publicNotification = builder(context)
            .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle("Wake alarm")
            .setContentText("Alarm is ringing")
            .setPriority(Notification.PRIORITY_MAX)
            .setCategory(Notification.CATEGORY_ALARM)
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .setContentIntent(stopIntent)
            .setOngoing(true)
            .setAutoCancel(false)
            .build()
        val notification = builder(context)
            .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle("Wake alarm ringing now")
            .setContentText("Scheduled $scheduledTime · wake target $targetTime")
            .setStyle(Notification.BigTextStyle().bigText(privateText))
            .setPriority(Notification.PRIORITY_MAX)
            .setCategory(Notification.CATEGORY_ALARM)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setPublicVersion(publicNotification)
            .setFullScreenIntent(stopIntent, true)
            .setContentIntent(stopIntent)
            // The service posts it again; that must not sound a second time.
            .setOnlyAlertOnce(true)
            .setWhen(System.currentTimeMillis())
            .setShowWhen(true)
            .setOngoing(true)
            .setAutoCancel(false)
            .build()

        return notification
    }

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            context.getSystemService(NotificationManager::class.java)
                .createNotificationChannel(AlarmNotificationChannel.create())
        }
    }

    fun builder(context: Context): Notification.Builder {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, AlarmNotificationChannel.ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
    }
}
