package dev.xpa.calarm

import android.content.ContentResolver
import android.content.ContentUris
import android.provider.CalendarContract.Attendees
import android.provider.CalendarContract.Calendars
import android.provider.CalendarContract.Events
import android.provider.CalendarContract.Instances

/** Reads calendars and expanded event instances synced to this device. */
internal class DeviceCalendarReader(private val resolver: ContentResolver) {
    fun listCalendars(): List<Map<String, Any?>> {
        val projection = arrayOf(
            Calendars._ID,
            Calendars.CALENDAR_DISPLAY_NAME,
            Calendars.ACCOUNT_NAME,
            Calendars.ACCOUNT_TYPE,
            Calendars.CALENDAR_COLOR,
            Calendars.VISIBLE,
        )
        val sortOrder = "${Calendars.ACCOUNT_NAME}, ${Calendars.CALENDAR_DISPLAY_NAME}"
        val calendars = mutableListOf<Map<String, Any?>>()
        val cursor = resolver.query(Calendars.CONTENT_URI, projection, null, null, sortOrder)
            ?: error("Calendar provider is unavailable.")
        cursor.use {
            while (it.moveToNext()) {
                calendars += mapOf(
                    "id" to it.getLong(0).toString(),
                    "name" to it.getString(1).orEmpty(),
                    "accountName" to it.getString(2).orEmpty(),
                    "isGoogle" to (it.getString(3) == GOOGLE_ACCOUNT_TYPE),
                    "color" to it.getInt(4),
                    "isVisible" to (it.getInt(5) != 0),
                )
            }
        }
        return calendars
    }

    fun fetchEvents(
        startMillis: Long,
        endMillis: Long,
        calendarIds: List<Long>,
    ): List<Map<String, Any?>> {
        if (calendarIds.isEmpty()) return emptyList()

        val projection = arrayOf(
            Instances.EVENT_ID,
            Instances.CALENDAR_ID,
            Instances.TITLE,
            Instances.BEGIN,
            Instances.END,
            Instances.ALL_DAY,
            Instances.DISPLAY_COLOR,
            Instances.STATUS,
            Instances.SELF_ATTENDEE_STATUS,
        )
        // All-day instances are stored at UTC midnights, so a range given in
        // local time can miss them by up to a UTC offset. The Dart side drops
        // whatever falls outside the days it asked for.
        val uri = Instances.CONTENT_URI.buildUpon().also {
            ContentUris.appendId(it, startMillis - DAY_MILLIS)
            ContentUris.appendId(it, endMillis + DAY_MILLIS)
        }.build()
        val selection = "${Instances.CALENDAR_ID} IN (${calendarIds.joinToString(",")})"
        val events = mutableListOf<Map<String, Any?>>()
        val cursor = resolver.query(uri, projection, selection, null, "${Instances.BEGIN} ASC")
            ?: error("Calendar provider is unavailable.")
        cursor.use {
            while (it.moveToNext()) {
                val canceled = !it.isNull(7) && it.getInt(7) == Events.STATUS_CANCELED
                val declined = it.getInt(8) == Attendees.ATTENDEE_STATUS_DECLINED
                if (canceled || declined) continue

                val begin = it.getLong(3)
                val end = it.getLong(4)
                val allDay = it.getInt(5) != 0
                events += mapOf(
                    "id" to it.getLong(0).toString(),
                    "calendarId" to it.getLong(1).toString(),
                    "title" to it.getString(2).orEmpty(),
                    "color" to it.getInt(6),
                    "allDay" to allDay,
                ) + if (allDay) {
                    val startDay = Math.floorDiv(begin, DAY_MILLIS)
                    mapOf(
                        "startDay" to startDay,
                        // Some sources store a one-day event with end == begin.
                        "endDayExclusive" to maxOf(startDay + 1, Math.floorDiv(end, DAY_MILLIS)),
                    )
                } else {
                    mapOf("startMillis" to begin, "endMillis" to end)
                }
            }
        }
        return events
    }

    private companion object {
        const val GOOGLE_ACCOUNT_TYPE = "com.google"
        const val DAY_MILLIS = 86_400_000L
    }
}
