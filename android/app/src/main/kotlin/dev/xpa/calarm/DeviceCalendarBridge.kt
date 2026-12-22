package dev.xpa.calarm

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executor
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/** Read-only access to the device calendars. See docs/platform/device-calendar-channel.md. */
class DeviceCalendarBridge internal constructor(
    private val activity: Activity,
    private val queryExecutor: Executor,
    private val postResult: (() -> Unit) -> Unit,
) : MethodChannel.MethodCallHandler {
    private val reader = DeviceCalendarReader(activity.applicationContext.contentResolver)
    private var pendingPermissionResult: MethodChannel.Result? = null

    constructor(activity: Activity) : this(
        activity,
        Executors.newSingleThreadExecutor(),
        Handler(Looper.getMainLooper()).let { handler -> { block -> handler.post(block) } },
    )

    fun register(binaryMessenger: BinaryMessenger) {
        MethodChannel(binaryMessenger, CHANNEL_NAME).setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getPermissionStatus" -> result.success(permissionStatus())
            "requestPermission" -> requestPermission(result)
            "openSettings" -> openSettings(result)
            "listCalendars" -> query(result) { reader.listCalendars() }
            "fetchEvents" -> fetchEvents(call, result)
            else -> result.notImplemented()
        }
    }

    fun onRequestPermissionsResult(requestCode: Int): Boolean {
        if (requestCode != PERMISSION_REQUEST_CODE) return false
        val result = pendingPermissionResult ?: return true
        pendingPermissionResult = null
        result.success(permissionStatus())
        return true
    }

    fun detach() {
        pendingPermissionResult?.error("UNAVAILABLE", "Activity was destroyed.", null)
        pendingPermissionResult = null
        (queryExecutor as? ExecutorService)?.shutdown()
    }

    private fun permissionGranted(): Boolean =
        activity.checkSelfPermission(Manifest.permission.READ_CALENDAR) ==
            PackageManager.PERMISSION_GRANTED

    private fun permissionStatus(): String = if (permissionGranted()) "granted" else "denied"

    private fun requestPermission(result: MethodChannel.Result) {
        if (permissionGranted()) {
            result.success("granted")
            return
        }
        if (pendingPermissionResult != null) {
            result.error("BUSY", "A calendar permission request is already pending.", null)
            return
        }
        pendingPermissionResult = result
        activity.requestPermissions(
            arrayOf(Manifest.permission.READ_CALENDAR),
            PERMISSION_REQUEST_CODE,
        )
    }

    private fun openSettings(result: MethodChannel.Result) {
        try {
            activity.startActivity(
                Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.fromParts("package", activity.packageName, null),
                ),
            )
            result.success(null)
        } catch (error: RuntimeException) {
            result.error("UNAVAILABLE", error.message, null)
        }
    }

    private fun fetchEvents(call: MethodCall, result: MethodChannel.Result) {
        val startMillis = call.argument<Number>("startMillis")?.toLong()
        val endMillis = call.argument<Number>("endMillis")?.toLong()
        val calendarIds = call.argument<List<*>>("calendarIds")
        if (startMillis == null || endMillis == null || calendarIds == null) {
            result.error("INVALID_REQUEST", "startMillis, endMillis and calendarIds are required.", null)
            return
        }
        val ids = calendarIds.mapNotNull { (it as? String)?.toLongOrNull() }
        query(result) { reader.fetchEvents(startMillis, endMillis, ids) }
    }

    private fun query(result: MethodChannel.Result, block: () -> Any) {
        if (!permissionGranted()) {
            result.error("PERMISSION_DENIED", "Calendar permission is not granted.", null)
            return
        }
        queryExecutor.execute {
            try {
                val value = block()
                postResult { result.success(value) }
            } catch (error: RuntimeException) {
                postResult { result.error("UNAVAILABLE", error.message, null) }
            }
        }
    }

    private companion object {
        const val CHANNEL_NAME = "net.xpadev.calarm/device_calendar"
        const val PERMISSION_REQUEST_CODE = 7104
    }
}
