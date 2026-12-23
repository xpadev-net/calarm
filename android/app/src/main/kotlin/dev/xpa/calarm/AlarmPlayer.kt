package dev.xpa.calarm

import android.content.Context
import android.media.AudioAttributes
import android.media.Ringtone
import android.media.RingtoneManager
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager

/** The looping alarm sound and vibration. */
internal class AlarmPlayer(private val context: Context) {
    private var ringtone: Ringtone? = null
    private var vibrator: Vibrator? = null

    fun play(vibrate: Boolean) {
        startSound()
        if (vibrate) startVibration() else stopVibration()
    }

    fun stop() {
        ringtone?.stop()
        ringtone = null
        stopVibration()
    }

    private fun startSound() {
        ringtone?.let {
            // play() does nothing while the alarm volume is zero, so try again.
            if (!it.isPlaying) it.play()
            return
        }
        val alarmUri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM)
            ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        ringtone = RingtoneManager.getRingtone(context, alarmUri)?.apply {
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
            context.getSystemService(VibratorManager::class.java)
        },
        vibratorProvider: () -> Vibrator? = {
            context.getSystemService(Vibrator::class.java)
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
}
