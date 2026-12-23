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
import org.junit.Assert.assertNull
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
class AndroidAlarmLimitTest {
    private lateinit var context: Context
    private val base = System.currentTimeMillis() + 3_600_000
    private val realSetAlarmClock = setAlarmClock

    @After
    fun tearDown() {
        setAlarmClock = realSetAlarmClock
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
    fun `a nearer alarm displaces the latest one at the limit`() {
        val bridge = limitedBridge(limit = 1)
        assertEquals("success", schedule(bridge, "far", 60_000)["status"])

        assertEquals("success", schedule(bridge, "near", 0)["status"])

        assertEquals(listOf(id("near")), armedIds())
        assertNull(AlarmStore(context).get(id("far")))

        val further = schedule(bridge, "further", 120_000)
        assertEquals("alarmLimit", further["failureReason"])
        assertNull(further["platformAlarmId"])
        assertEquals(listOf(id("near")), armedIds())

        // Neither a displaced nor a left out alarm blocks a later attempt.
        val roomy = AndroidAlarmBridge(context)
        assertEquals("success", schedule(roomy, "further", 120_000)["status"])
        assertEquals("success", schedule(roomy, "far", 60_000, generation = 1L)["status"])
    }

    @Test
    fun `the displaced alarm returns when the retry fails`() {
        val bridge = AndroidAlarmBridge(context)
        assertEquals("success", schedule(bridge, "far", 60_000)["status"])
        var attempts = 0
        bridge.setBeforeAlarmManagerMutationForTest {
            attempts += 1
            if (attempts == 1) throw limitError()
            throw IllegalStateException("retry failed")
        }

        assertEquals("failure", schedule(bridge, "near", 0)["status"])

        assertEquals(listOf(id("far")), armedIds())
        assertNotNull(AlarmStore(context).get(id("far")))
        assertEquals(
            "success",
            schedule(AndroidAlarmBridge(context), "far", 60_000)["status"],
        )
    }

    @Test
    fun `the displaced alarm returns when the new one cannot be saved`() {
        val bridge = AndroidAlarmBridge(context)
        assertEquals("success", schedule(bridge, "far", 60_000)["status"])

        listOf(false to true, true to false).forEachIndexed { index, (persists, activates) ->
            var attempts = 0
            val result = bridge.armAndPersistForTest(
                request = request("near-$index", 0),
                platformAlarmId = id("near-$index"),
                arm = {
                    attempts += 1
                    if (attempts == 1) throw limitError()
                },
                persist = { persists },
                cancel = { true },
                recordActive = { activates },
            )

            assertEquals("failure", result["status"])
            assertEquals(listOf(id("far")), armedIds())
            assertNotNull(AlarmStore(context).get(id("far")))
            assertEquals(
                ReservationAuthorityState.ACTIVE,
                ReservationAuthorityStore(context).load().reservations["far"]?.state,
            )
        }
    }

    @Test
    fun `recovery frees the replacement slot to restore the old alarm`() {
        assertEquals("success", schedule(AndroidAlarmBridge(context), "slot", 0)["status"])
        val old = AlarmStore(context).get(id("slot"))!!
        val staged = old.copy(reservationGeneration = 1L, platformAlarmIdOverride = null)
        val new = staged.copy(
            platformAlarmIdOverride = AlarmRequest.replacementPlatformAlarmId(staged),
        )
        // The process died after the new alarm took the old one's slot.
        assertTrue(
            AlarmReplacementJournalStore(context).save(AlarmReplacementJournal(old, new)),
        )
        val alarmManager = context.getSystemService(AlarmManager::class.java)
        alarmManager.cancel(AlarmIntents.receiver(context, old.platformAlarmId))
        armAlarmClock(context, alarmManager, new)
        setAlarmClock = { manager, info, receiver ->
            if (armedIds().isNotEmpty()) throw limitError()
            realSetAlarmClock(manager, info, receiver)
        }

        val recovery = AndroidAlarmReplacementRecovery.reconcile(context, context)

        assertTrue(recovery.message, recovery.isSuccess)
        assertEquals(listOf(old.platformAlarmId), armedIds())
        assertNull(AlarmReplacementJournalStore(context).load())
    }

    @Test
    fun `a new generation takes the slot of the one it replaces`() {
        val bridge = limitedBridge(limit = 1)
        assertEquals("success", schedule(bridge, "slot", 0)["status"])

        val replaced = schedule(bridge, "slot", 60_000, generation = 1L)

        assertEquals("success", replaced["status"])
        assertEquals(listOf(replaced["platformAlarmId"]), armedIds())
    }

    @Test
    fun `restore arms the nearest alarms and retires the rest`() {
        val bridge = AndroidAlarmBridge(context)
        schedule(bridge, "far", 60_000)
        schedule(bridge, "near", 0)
        val restored = mutableListOf<String>()

        AlarmRestore.restoreForTest(context, context) {
            if (restored.isNotEmpty()) throw limitError()
            restored += it.platformAlarmId
        }

        assertEquals(listOf(id("near")), restored)
        assertNull(AlarmStore(context).get(id("far")))
        assertEquals(
            ReservationAuthorityState.RETIRED,
            ReservationAuthorityStore(context).load().reservations["far"]?.state,
        )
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
    fun `coverage notice posts a notification`() {
        CoverageNotice.show(context)

        assertEquals(
            1,
            context.getSystemService(NotificationManager::class.java).activeNotifications.size,
        )
    }

    private fun request(reservationId: String, offsetMillis: Long) = AlarmRequest(
        occurrenceId = "occurrence-$reservationId",
        reservationId = reservationId,
        wakePlanId = "plan",
        scheduledAtMillis = base + offsetMillis,
        targetAtMillis = base + offsetMillis,
        soundId = "default",
        vibrationEnabled = false,
    )

    private fun limitError() =
        IllegalStateException("Maximum limit of concurrent alarms 500 reached for uid: u0a1")

    private fun limitedBridge(limit: Int) = AndroidAlarmBridge(context).also {
        it.setBeforeAlarmManagerMutationForTest {
            if (armedIds().size >= limit) throw limitError()
        }
    }

    private fun id(reservationId: String) = "android:reservation:$reservationId"

    private fun armedIds(): List<String?> =
        Shadows.shadowOf(context.getSystemService(AlarmManager::class.java))
            .scheduledAlarms
            .map {
                Shadows.shadowOf(it.operation).savedIntent
                    .getStringExtra(AlarmIntents.EXTRA_PLATFORM_ALARM_ID)
            }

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
