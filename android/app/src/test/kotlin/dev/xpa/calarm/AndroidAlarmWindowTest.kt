package dev.xpa.calarm

import android.app.AlarmManager
import android.app.NotificationManager
import android.app.job.JobScheduler
import android.content.Context
import android.os.Build
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.time.Instant
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.After
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowAlarmManager

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [32])
class AndroidAlarmWindowTest {
    private lateinit var context: Context
    private val base = System.currentTimeMillis() + 3_600_000
    private val defaultWindow = armedAlarmWindow

    @After
    fun tearDown() {
        armedAlarmWindow = defaultWindow
    }

    @Before
    fun setUp() {
        context = RuntimeEnvironment.getApplication()
        val storage = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            context.createDeviceProtectedStorageContext()
        } else {
            context
        }
        listOf(
            "native_alarm_store",
            "native_alarm_replacement_journal",
            "native_alarm_activation_cleanup",
            "native_alarm_reservation_authority",
        ).forEach {
            storage.getSharedPreferences(it, Context.MODE_PRIVATE).edit().clear().commit()
        }
        ShadowAlarmManager.reset()
        ShadowAlarmManager.setCanScheduleExactAlarms(true)
        context.getSystemService(NotificationManager::class.java)
            .createNotificationChannel(AlarmNotificationChannel.create())
    }

    @Test
    fun `only the nearest alarms are registered and all stay reserved`() {
        armedAlarmWindow = 2
        val bridge = AndroidAlarmBridge(context)
        schedule(bridge, "b", 60_000)
        schedule(bridge, "c", 120_000)
        assertEquals("success", schedule(bridge, "d", 180_000)["status"])
        assertEquals(setOf(id("b"), id("c")), armedIds())

        schedule(bridge, "a", 0)

        assertEquals(setOf(id("a"), id("b")), armedIds())
        val rows = call(bridge, "getInventory", "unused" to null)["reservations"] as List<*>
        assertEquals(List(4) { "scheduled" }, rows.map { (it as Map<*, *>)["status"] })
    }

    @Test
    fun `a fired alarm makes room for the next one`() {
        armedAlarmWindow = 1
        val bridge = AndroidAlarmBridge(context)
        schedule(bridge, "near", 0)
        schedule(bridge, "far", 60_000)

        AlarmReceiver().onReceive(
            context,
            Shadows.shadowOf(AlarmIntents.receiver(context, id("near"))).savedIntent,
        )

        assertTrue(id("far") in armedIds())
    }

    @Test
    fun `a cancelled alarm makes room for the next one`() {
        armedAlarmWindow = 1
        val bridge = AndroidAlarmBridge(context)
        schedule(bridge, "near", 0)
        schedule(bridge, "far", 60_000)

        call(
            bridge,
            "cancelOccurrences",
            "alarms" to listOf(
                mapOf(
                    "occurrenceId" to "occurrence-near",
                    "reservationId" to "near",
                    "platformAlarmId" to id("near"),
                ),
            ),
        )

        assertEquals(setOf(id("far")), armedIds())
    }

    @Test
    fun `restore registers only the window`() {
        val bridge = AndroidAlarmBridge(context)
        schedule(bridge, "far", 60_000)
        schedule(bridge, "near", 0)
        ShadowAlarmManager.reset()
        ShadowAlarmManager.setCanScheduleExactAlarms(true)
        armedAlarmWindow = 1

        AlarmRestore.restore(context)

        assertEquals(setOf(id("near")), armedIds())
        assertNotNull(AlarmStore(context).get(id("far")))
    }

    @Test
    fun `coverage notice is a persisted job that takes no alarm slot`() {
        val scheduler = context.getSystemService(JobScheduler::class.java)
        val bridge = AndroidAlarmBridge(context)

        setNotice(bridge, System.currentTimeMillis() + 3_600_000)
        setNotice(bridge, System.currentTimeMillis() + 7_200_000)

        val job = scheduler.allPendingJobs.single()
        assertTrue(job.isPersisted)
        assertTrue(job.minLatencyMillis > 3_600_000)
        assertTrue(armedIds().isEmpty())

        setNotice(bridge, null)
        assertTrue(scheduler.allPendingJobs.isEmpty())
    }

    @Test
    fun `only the current coverage notice is posted`() {
        val bridge = AndroidAlarmBridge(context)
        val notifications = context.getSystemService(NotificationManager::class.java)
        val first = System.currentTimeMillis() + 3_600_000
        setNotice(bridge, first)
        setNotice(bridge, first + 1)

        CoverageNotice.show(context, first)
        assertTrue(notifications.activeNotifications.isEmpty())
        CoverageNotice.show(context, first + 1)
        assertEquals(1, notifications.activeNotifications.size)

        setNotice(bridge, null)
        CoverageNotice.show(context, first + 1)
        assertTrue(notifications.activeNotifications.isEmpty())
    }

    private fun id(reservationId: String) = "android:reservation:$reservationId"

    private fun armedIds(): Set<String?> =
        Shadows.shadowOf(context.getSystemService(AlarmManager::class.java))
            .scheduledAlarms
            .map {
                Shadows.shadowOf(it.operation).savedIntent
                    .getStringExtra(AlarmIntents.EXTRA_PLATFORM_ALARM_ID)
            }
            .toSet()

    private fun schedule(
        bridge: AndroidAlarmBridge,
        reservationId: String,
        offsetMillis: Long,
        generation: Long = 0L,
    ): Map<*, *> {
        val scheduledAt = Instant.ofEpochMilli(base + offsetMillis).toString()
        val response = call(
            bridge,
            "scheduleOccurrences",
            "occurrences" to listOf(
                mapOf(
                    "occurrenceId" to "occurrence-$reservationId",
                    "reservationId" to reservationId,
                    "reservationGeneration" to generation,
                    "wakePlanId" to "plan",
                    "scheduledAt" to scheduledAt,
                    "targetAt" to scheduledAt,
                    "soundId" to "default",
                    "vibrationEnabled" to false,
                ),
            ),
        )
        return (response["occurrences"] as List<*>).single() as Map<*, *>
    }

    private fun setNotice(bridge: AndroidAlarmBridge, notifyAtMillis: Long?) {
        call(bridge, "setCoverageNotice", "notifyAtMillis" to notifyAtMillis)
    }

    private fun call(
        bridge: AndroidAlarmBridge,
        method: String,
        argument: Pair<String, Any?>,
    ): Map<*, *> {
        var response: Map<*, *>? = null
        bridge.onMethodCall(
            MethodCall(method, mapOf("schemaVersion" to 1, argument)),
            object : MethodChannel.Result {
                override fun success(result: Any?) {
                    response = result as Map<*, *>
                }

                override fun error(code: String, message: String?, details: Any?) {
                    throw AssertionError("$code: $message")
                }

                override fun notImplemented() {
                    throw AssertionError("$method is not implemented")
                }
            },
        )
        return response!!
    }
}
