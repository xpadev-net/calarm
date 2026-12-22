package dev.xpa.calarm

import android.Manifest
import android.app.Activity
import android.app.Application
import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.provider.CalendarContract
import android.provider.CalendarContract.Attendees
import android.provider.CalendarContract.Events
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [33])
class DeviceCalendarBridgeTest {
    private lateinit var application: Application
    private lateinit var activity: Activity
    private lateinit var provider: FakeCalendarProvider
    private lateinit var bridge: DeviceCalendarBridge

    @Before
    fun setUp() {
        application = RuntimeEnvironment.getApplication()
        Shadows.shadowOf(application).denyPermissions(Manifest.permission.READ_CALENDAR)
        activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        provider = Robolectric.setupContentProvider(
            FakeCalendarProvider::class.java,
            CalendarContract.AUTHORITY,
        )
        bridge = DeviceCalendarBridge(activity, { it.run() }, { it() })
    }

    @After
    fun tearDown() {
        activity.finish()
    }

    @Test
    fun `permission request answers once the user has decided`() {
        val result = invoke("requestPermission")
        assertNull(result.value)

        Shadows.shadowOf(application).grantPermissions(Manifest.permission.READ_CALENDAR)
        assertTrue(bridge.onRequestPermissionsResult(7104))

        assertEquals("granted", result.value)
    }

    @Test
    fun `reading without permission is an error`() {
        assertEquals("PERMISSION_DENIED", invoke("listCalendars").errorCode)
    }

    @Test
    fun `lists calendars and recognizes Google accounts`() {
        Shadows.shadowOf(application).grantPermissions(Manifest.permission.READ_CALENDAR)
        provider.rows = listOf(
            listOf(1L, "Work", "me@example.com", "com.google", -1, 1),
            listOf(2L, "Local", "Phone", "LOCAL", -1, 0),
        )

        val calendars = invoke("listCalendars").value as List<*>

        assertEquals(
            listOf("1" to true, "2" to false),
            calendars.map { (it as Map<*, *>)["id"] to it["isGoogle"] },
        )
        assertEquals(listOf(true, false), calendars.map { (it as Map<*, *>)["isVisible"] })
    }

    @Test
    fun `fetches timed and all-day events without canceled or declined ones`() {
        Shadows.shadowOf(application).grantPermissions(Manifest.permission.READ_CALENDAR)
        val confirmed = Events.STATUS_CONFIRMED
        val accepted = Attendees.ATTENDEE_STATUS_ACCEPTED
        val declined = Attendees.ATTENDEE_STATUS_DECLINED
        provider.rows = listOf(
            listOf(1L, 5L, "Meeting", 1000L, 2000L, 0, -1, confirmed, accepted),
            listOf(2L, 5L, null, DAY, 3 * DAY, 1, -1, null, 0),
            listOf(3L, 5L, "Canceled", 0L, 1L, 0, -1, Events.STATUS_CANCELED, 0),
            listOf(4L, 5L, "Declined", 0L, 1L, 0, -1, confirmed, declined),
            listOf(5L, 5L, "No end", DAY, DAY, 1, -1, confirmed, accepted),
        )

        val events = invoke(
            "fetchEvents",
            mapOf("startMillis" to 10 * DAY, "endMillis" to 11 * DAY, "calendarIds" to listOf("5")),
        ).value as List<*>

        assertEquals(listOf("1", "2", "5"), events.map { (it as Map<*, *>)["id"] })
        val timed = events[0] as Map<*, *>
        assertEquals(1000L, timed["startMillis"])
        assertEquals(2000L, timed["endMillis"])
        val allDay = events[1] as Map<*, *>
        assertEquals("", allDay["title"])
        assertEquals(1L, allDay["startDay"])
        assertEquals(3L, allDay["endDayExclusive"])
        assertEquals(2L, (events[2] as Map<*, *>)["endDayExclusive"])
        assertEquals("calendar_id IN (5)", provider.lastSelection)
        assertEquals(
            listOf((9 * DAY).toString(), (12 * DAY).toString()),
            provider.lastUri!!.pathSegments.takeLast(2),
        )
    }

    private fun invoke(method: String, arguments: Any? = null): CapturedResult {
        return CapturedResult().also { bridge.onMethodCall(MethodCall(method, arguments), it) }
    }

    class CapturedResult : MethodChannel.Result {
        var value: Any? = null
        var errorCode: String? = null

        override fun success(result: Any?) {
            value = result
        }

        override fun error(code: String, message: String?, details: Any?) {
            errorCode = code
        }

        override fun notImplemented() {
            errorCode = "notImplemented"
        }
    }

    class FakeCalendarProvider : ContentProvider() {
        var rows: List<List<Any?>> = emptyList()
        var lastUri: Uri? = null
        var lastSelection: String? = null

        override fun onCreate() = true

        override fun query(
            uri: Uri,
            projection: Array<out String>?,
            selection: String?,
            selectionArgs: Array<out String>?,
            sortOrder: String?,
        ): Cursor {
            lastUri = uri
            lastSelection = selection
            return MatrixCursor(projection!!).apply { rows.forEach { addRow(it) } }
        }

        override fun getType(uri: Uri): String? = null
        override fun insert(uri: Uri, values: ContentValues?): Uri? = null
        override fun delete(uri: Uri, selection: String?, args: Array<out String>?) = 0
        override fun update(
            uri: Uri,
            values: ContentValues?,
            selection: String?,
            args: Array<out String>?,
        ) = 0
    }

    private companion object {
        const val DAY = 86_400_000L
    }
}
