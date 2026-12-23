package dev.xpa.calarm

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import android.util.Log

/**
 * The "open the app" notification shown before the reservations run out. It is a persisted
 * JobScheduler job rather than an alarm, so it survives reboots and app updates without
 * taking one of the alarm slots. Being a few hours late does not matter here.
 */
internal object CoverageNotice {
    private const val JOB_ID = 0x43414c01
    private const val CHANNEL_ID = "reservation_notices"
    private const val TAG = "calarm.coverageNotice"
    private const val PREFERENCES_NAME = "coverage_notice"
    private const val KEY_NOTIFY_AT = "notifyAtMillis"
    private val lock = Any()

    fun set(context: Context, notifyAtMillis: Long?): Unit = synchronized(lock) {
        val editor = preferences(context).edit()
        if (notifyAtMillis == null) {
            editor.remove(KEY_NOTIFY_AT)
        } else {
            editor.putLong(KEY_NOTIFY_AT, notifyAtMillis)
        }
        check(editor.commit()) { "Failed to persist the coverage notice." }
        val scheduler = context.getSystemService(JobScheduler::class.java)
        context.getSystemService(NotificationManager::class.java).cancel(TAG, JOB_ID)
        if (notifyAtMillis == null) {
            scheduler.cancel(JOB_ID)
            return@synchronized
        }
        val job = JobInfo.Builder(
            JOB_ID,
            ComponentName(context, CoverageNoticeJobService::class.java),
        )
            .setMinimumLatency((notifyAtMillis - System.currentTimeMillis()).coerceAtLeast(0L))
            .setExtras(PersistableBundle().apply { putLong(KEY_NOTIFY_AT, notifyAtMillis) })
            .setPersisted(true)
            .build()
        check(scheduler.schedule(job) == JobScheduler.RESULT_SUCCESS) {
            "Failed to schedule the coverage notice."
        }
    }

    /** The job's time. */
    fun timeOf(params: JobParameters?): Long? = params?.extras?.getLong(KEY_NOTIFY_AT)

    /**
     * Posts the notice of the job set for [notifyAtMillis], unless it was cancelled or moved
     * after that job started. Without notification permission the system drops it.
     */
    fun show(context: Context, notifyAtMillis: Long?): Unit = synchronized(lock) {
        if (notifyAtMillis != preferences(context).getLong(KEY_NOTIFY_AT, -1L)) {
            return@synchronized
        }
        val manager = context.getSystemService(NotificationManager::class.java)
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "Alarm reservation notices",
                    NotificationManager.IMPORTANCE_DEFAULT,
                ),
            )
            Notification.Builder(context, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context)
        }
        context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
            builder.setContentIntent(
                PendingIntent.getActivity(context, JOB_ID, it, PendingIntent.FLAG_IMMUTABLE),
            )
        }
        val text = "Your alarms are about to run out. Open Calarm to extend them."
        val notification = builder
            .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
            .setContentTitle("Calarm")
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setAutoCancel(true)
            .build()
        try {
            manager.notify(TAG, JOB_ID, notification)
        } catch (error: RuntimeException) {
            Log.w(TAG, "The coverage notice could not be shown.", error)
        }
    }

    private fun preferences(context: Context) =
        context.getSharedPreferences(PREFERENCES_NAME, Context.MODE_PRIVATE)
}

class CoverageNoticeJobService : JobService() {
    override fun onStartJob(params: JobParameters?): Boolean {
        CoverageNotice.show(this, CoverageNotice.timeOf(params))
        return false
    }

    override fun onStopJob(params: JobParameters?): Boolean = false
}
