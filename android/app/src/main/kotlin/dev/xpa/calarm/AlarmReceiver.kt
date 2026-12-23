package dev.xpa.calarm

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.util.Log
import org.json.JSONObject

class AlarmReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val platformAlarmId = intent.getStringExtra(AlarmIntents.EXTRA_PLATFORM_ALARM_ID) ?: return
        try {
            admit(context, platformAlarmId)
        } finally {
            // The alarm that fired left room for the next one.
            syncArmedAlarms(context, context, delivering = platformAlarmId)
        }
    }

    private fun admit(context: Context, platformAlarmId: String) {
        val recovery = AndroidAlarmReplacementRecovery.reconcile(
            storageContext = context,
            serviceContext = context,
            admittingPlatformAlarmId = platformAlarmId,
        )
        if (!recovery.isSuccess) {
            if (
                replacementRecoveryClaims(
                    recoveryContext = context,
                    platformAlarmId = platformAlarmId,
                )
            ) {
                Log.e(
                    TAG,
                    "Failed to recover native alarm replacement before delivery admission: " +
                        recovery.message,
                )
                return
            }
            Log.w(
                TAG,
                "Ignoring unrelated native alarm replacement recovery failure for delivery: " +
                    recovery.message,
            )
        }
        // A cancel cannot remove the alarm between it being marked and delivered.
        AndroidAlarmMutationTransaction.run {
            val store = AlarmStore(context)
            val request = store.get(platformAlarmId)
            if (request == null) return@run
            if (
                request.platformAlarmId != platformAlarmId ||
                !request.hasCanonicalPlatformAlarmId()
            ) return@run
            if (request.state == AlarmState.RINGING) return@run
            if (!store.markRinging(platformAlarmId)) return@run
            deliverAlreadyRingingAlarm(context, store, request)
        }
    }

    /**
     * Delivers [request] (notification, full-screen intent, vibration) as if it had just
     * fired. Callers must have already transitioned the persisted row to [AlarmState.RINGING]
     * (e.g. via [AlarmStore.markRinging]) *and* checked it wasn't already ringing beforehand —
     * every call site (a normal fire, a boot catch-up, an inventory catch-up) gates on that
     * check, which is what keeps repeated invocations from re-delivering; this function itself
     * has no such guard.
     */
    internal fun deliverAlreadyRingingAlarm(
        context: Context,
        store: AlarmStore,
        request: AlarmRequest,
    ): Boolean {
        val platformAlarmId = request.platformAlarmId
        val delivered = deliverAlarm(
            store = store,
            platformAlarmId = platformAlarmId,
            notification = {
                showAlarmNotification(
                    context,
                    platformAlarmId,
                    request,
                    store.nextScheduledAfter(request.wakePlanId, request.scheduledAtMillis),
                )
            },
            screen = { openAlarmScreen(context, platformAlarmId) },
            sound = { check(AlarmSoundService.refresh(context)) },
            vibration = if (request.vibrationEnabled) ({ vibrate(context) }) else null,
            recordDelivered = {
                if (!AlarmEventStore(context).appendDelivered(platformAlarmId, System.currentTimeMillis())) {
                    Log.e(TAG, "Failed to persist a delivered native alarm event.")
                }
            },
        )
        if (!delivered) AlarmSoundService.refresh(context)
        return delivered
    }

    private fun replacementRecoveryClaims(
        recoveryContext: Context,
        platformAlarmId: String,
    ): Boolean {
        val storageContext = if (
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.N &&
                !recoveryContext.isDeviceProtectedStorage
        ) {
            recoveryContext.createDeviceProtectedStorageContext()
        } else {
            recoveryContext
        }
        val rawJournal = storageContext
            .getSharedPreferences(REPLACEMENT_JOURNAL_PREFERENCES, Context.MODE_PRIVATE)
            .getString(REPLACEMENT_JOURNAL_KEY, null)
            ?: return true
        val journal = try {
            AlarmReplacementJournalStore(recoveryContext).load()
        } catch (_: Exception) {
            return rawJournal.contains(JSONObject.quote(platformAlarmId))
        } ?: return true
        return platformAlarmId == journal.old.platformAlarmId ||
            platformAlarmId == journal.new.platformAlarmId
    }

    internal fun deliverAlarm(
        store: AlarmStore,
        platformAlarmId: String,
        notification: () -> Unit,
        screen: () -> Unit,
        vibration: (() -> Unit)?,
        recordDelivered: () -> Unit = {},
        sound: (() -> Unit)? = null,
    ): Boolean {
        if (deliverFallbacks(notification, screen, vibration, recordDelivered, sound)) return true
        if (!store.remove(platformAlarmId)) {
            Log.e(TAG, "Failed to remove an undeliverable ringing alarm from native storage.")
        }
        return false
    }

    internal fun deliverFallbacks(
        notification: () -> Unit,
        screen: () -> Unit,
        vibration: (() -> Unit)?,
        recordFirstDelivery: () -> Unit = {},
        sound: (() -> Unit)? = null,
    ): Boolean {
        var delivered = false
        fun markDelivered() {
            if (delivered) return
            delivered = true
            recordFirstDelivery()
        }
        try {
            notification()
            markDelivered()
        } catch (error: SecurityException) {
            Log.w(TAG, "Notification permission was revoked while delivering an alarm.", error)
        } catch (error: RuntimeException) {
            Log.w(TAG, "Alarm notification delivery failed.", error)
        }
        try {
            screen()
            markDelivered()
        } catch (error: SecurityException) {
            Log.w(TAG, "Full-screen alarm access was revoked while delivering an alarm.", error)
        } catch (error: RuntimeException) {
            Log.w(TAG, "Alarm screen delivery failed.", error)
        }
        if (vibration != null) {
            try {
                vibration()
                markDelivered()
            } catch (error: SecurityException) {
                Log.w(TAG, "Vibration permission was unavailable while delivering an alarm.", error)
            } catch (error: RuntimeException) {
                Log.w(TAG, "Alarm vibration failed.", error)
            }
        }
        // Last, so that its looping vibration replaces the one-shot one above.
        if (sound != null) {
            try {
                sound()
                markDelivered()
            } catch (error: RuntimeException) {
                Log.w(TAG, "Alarm sound service could not be started.", error)
            }
        }
        return delivered
    }

    private fun showAlarmNotification(
        context: Context,
        platformAlarmId: String,
        request: AlarmRequest,
        nextAlarm: AlarmRequest?,
    ) {
        val notificationManager = context.getSystemService(NotificationManager::class.java)
        val notification = AlarmNotifications.build(context, platformAlarmId, request, nextAlarm)
        notificationManager.notify(AlarmNotifications.id(platformAlarmId), notification)
    }

    private fun openAlarmScreen(context: Context, platformAlarmId: String) {
        context.startActivity(AlarmIntents.stopActivityIntent(context, platformAlarmId))
    }

    private fun vibrate(context: Context) {
        val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            context.getSystemService(VibratorManager::class.java).defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            context.getSystemService(Vibrator::class.java)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            vibrator.vibrate(VibrationEffect.createOneShot(1_000, VibrationEffect.DEFAULT_AMPLITUDE))
        } else {
            @Suppress("DEPRECATION")
            vibrator.vibrate(1_000)
        }
    }

    private companion object {
        const val TAG = "CalarmAlarmReceiver"
        const val REPLACEMENT_JOURNAL_PREFERENCES = "native_alarm_replacement_journal"
        const val REPLACEMENT_JOURNAL_KEY = "active"
    }
}
