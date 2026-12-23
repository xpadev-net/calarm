package dev.xpa.calarm

import android.app.AlarmManager
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.util.Log

/**
 * Plays the looping alarm sound and vibration while any stored alarm is
 * ringing, so they do not depend on the stop screen being shown: Android shows
 * only a notification while the device is in use.
 */
class AlarmSoundService : Service() {
    private val player = AlarmPlayer(this)

    override fun onBind(intent: Intent?): IBinder? = null

    // Under the lock, so that a cancel either comes before the ringing rows are
    // read, or stops the service once it is in the foreground.
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int =
        AndroidAlarmMutationTransaction.run {
            val store = AlarmStore(this)
            val ringing = currentlyRinging(this)
            val current = ringing.maxByOrNull { it.scheduledAtMillis }
            // A service started for the foreground has to enter it even when there
            // is nothing left to ring.
            val inForeground = try {
                enterForeground(store, current)
                true
            } catch (error: RuntimeException) {
                Log.e(TAG, "Failed to run the alarm sound service in the foreground.", error)
                false
            }
            // Cleared only now, so that a cancel cannot stop the service before this.
            startPending = false
            if (current == null || !inForeground) {
                stopSelf()
                return@run START_NOT_STICKY
            }
            player.play(vibrate = ringing.any { it.vibrationEnabled })
            START_STICKY
        }

    override fun onDestroy() {
        player.stop()
        super.onDestroy()
    }

    private fun enterForeground(store: AlarmStore, request: AlarmRequest?) {
        val id = request?.let { AlarmNotifications.id(it.platformAlarmId) } ?: IDLE_NOTIFICATION_ID
        val notification = if (request != null) {
            AlarmNotifications.build(
                this,
                request.platformAlarmId,
                request,
                store.nextScheduledAfter(request.wakePlanId, request.scheduledAtMillis),
            )
        } else {
            AlarmNotifications.ensureChannel(this)
            AlarmNotifications.builder(this)
                .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
                .setContentTitle("Wake alarm")
                .build()
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(id, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SYSTEM_EXEMPTED)
        } else {
            startForeground(id, notification)
        }
    }

    companion object {
        private const val TAG = "CalarmAlarmSound"
        private const val IDLE_NOTIFICATION_ID = 1
        internal const val MAX_RINGING_MILLIS = 60L * 60 * 1000

        private var startPending = false

        /** Ringing rows, dropping any that were left behind long ago. */
        private fun currentlyRinging(context: Context): List<AlarmRequest> {
            val store = AlarmStore(context)
            val oldest = System.currentTimeMillis() - MAX_RINGING_MILLIS
            val (current, abandoned) = store.ringing().partition {
                (it.ringingSinceMillis ?: it.scheduledAtMillis) >= oldest
            }
            abandoned.forEach {
                store.removeStopped(it.platformAlarmId)
                context.getSystemService(NotificationManager::class.java)
                    .cancel(AlarmNotifications.id(it.platformAlarmId))
            }
            return current
        }

        private fun mayRunInForeground(context: Context): Boolean {
            return Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE ||
                context.getSystemService(AlarmManager::class.java).canScheduleExactAlarms()
        }

        /**
         * Starts, updates or stops the service to match the stored ringing
         * alarms. Returns false if Android refused to start it.
         */
        fun refresh(context: Context): Boolean = AndroidAlarmMutationTransaction.run {
                val appContext = context.applicationContext
                val intent = Intent(appContext, AlarmSoundService::class.java)
                try {
                    if (currentlyRinging(context).isEmpty()) {
                        // Stopping a service before it has entered the foreground
                        // crashes the app. A pending one stops itself instead.
                        if (!startPending) appContext.stopService(intent)
                    } else if (!mayRunInForeground(appContext)) {
                        // Android 14 throws from startForeground in this case.
                        return@run false
                    } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        appContext.startForegroundService(intent)
                        startPending = true
                    } else {
                        appContext.startService(intent)
                    }
                    true
                } catch (error: RuntimeException) {
                    Log.e(TAG, "Failed to update the alarm sound service.", error)
                    false
                }
        }
    }
}
