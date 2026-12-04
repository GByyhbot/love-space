package cn.iepose.lovespace.love_space

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.util.Log

internal object LocationRecoveryDiagnostics {
    private const val TAG = "LocationRecovery"
    @Volatile private var previousExit: Map<String, Any?> = emptyMap()
    @Volatile private var lastWatchdog: Map<String, Any?> = emptyMap()

    fun recordPreviousExit(context: Context) {
        previousExit = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            runCatching {
                val manager = context.getSystemService(ActivityManager::class.java)
                val exit = manager?.getHistoricalProcessExitReasons(context.packageName, 0, 1)
                    ?.firstOrNull()
                if (exit == null) mapOf("state" to "unavailable") else mapOf(
                    "state" to "recorded", "atMs" to exit.timestamp,
                    "reason" to exit.reason, "status" to exit.status,
                )
            }.getOrElse { mapOf("state" to "unavailable") }
        } else {
            mapOf("state" to "unsupported")
        }
        Log.i(TAG, "previousExit=$previousExit")
    }

    fun recordWatchdog(
        atMs: Long, expectedOn: Boolean?, running: Boolean?, action: String,
        lastCallbackAtMs: Long, lastUploadAtMs: Long,
    ) {
        val record = mapOf(
            "atMs" to atMs, "expectedOn" to expectedOn, "running" to running,
            "action" to action, "lastCallbackAtMs" to lastCallbackAtMs,
            "lastUploadAtMs" to lastUploadAtMs,
        )
        lastWatchdog = record
        Log.i(TAG, "watchdog=$record")
    }

    fun snapshot(lastCallbackAtMs: Long, lastUploadAtMs: Long) = mapOf(
        "previousExit" to previousExit,
        "lastWatchdog" to lastWatchdog,
        "lastCallbackAtMs" to lastCallbackAtMs,
        "lastUploadAtMs" to lastUploadAtMs,
    )
}
