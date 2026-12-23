package dev.xpa.calarm

import android.app.AlarmManager
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.Ringtone
import android.media.RingtoneManager
import android.os.Build
import android.os.IBinder
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log

/**
 * Plays the looping alarm sound and vibration while any stored alarm is
 * ringing, so they do not depend on the stop screen being shown: Android shows
 * only a notification while the device is in use.
 */
class AlarmSoundService : Service() {
    private var ringtone: Ringtone? = null
    private var vibrator: Vibrator? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val store = AlarmStore(this)
        startPending = false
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
        if (current == null || !inForeground) {
            stopSelf()
            return START_NOT_STICKY
        }
        startSound()
        if (ringing.any { it.vibrationEnabled }) startVibration() else stopVibration()
        return START_STICKY
    }

    override fun onDestroy() {
        ringtone?.stop()
        ringtone = null
        stopVibration()
        super.onDestroy()
    }

    private fun enterForeground(store: AlarmStore, request: AlarmRequest?) {
        val id = request?.platformAlarmId?.hashCode() ?: IDLE_NOTIFICATION_ID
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

    private fun startSound() {
        if (ringtone != null) return
        val alarmUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        ringtone = RingtoneManager.getRingtone(this, alarmUri)?.apply {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                audioAttributes = AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build()
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                isLooping = true
            }
            play()
        }
    }

    private fun startVibration() {
        stopVibration()
        val alarmVibrator = alarmVibrator() ?: return
        vibrator = alarmVibrator
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val effect = VibrationEffect.createWaveform(longArrayOf(0, 800, 400), 0)
            val attributes = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ALARM)
                .build()
            alarmVibrator.vibrate(effect, attributes)
        } else {
            @Suppress("DEPRECATION")
            alarmVibrator.vibrate(longArrayOf(0, 800, 400), 0)
        }
    }

    private fun stopVibration() {
        vibrator?.cancel()
        vibrator = null
    }

    internal fun alarmVibrator(
        vibratorManagerProvider: () -> VibratorManager? = {
            getSystemService(VibratorManager::class.java)
        },
        vibratorProvider: () -> Vibrator? = {
            getSystemService(Vibrator::class.java)
        },
    ): Vibrator? {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                vibratorManagerProvider()?.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                vibratorProvider()
            }
        } catch (_: RuntimeException) {
            null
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
                    .cancel(it.platformAlarmId.hashCode())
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
        fun refresh(context: Context): Boolean {
            val appContext = context.applicationContext
            val intent = Intent(appContext, AlarmSoundService::class.java)
            return try {
                if (currentlyRinging(context).isEmpty()) {
                    // Stopping a service before it has entered the foreground
                    // crashes the app. A pending one stops itself instead.
                    if (!startPending) appContext.stopService(intent)
                } else if (!mayRunInForeground(appContext)) {
                    // Android 14 throws from startForeground in this case.
                    return false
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
