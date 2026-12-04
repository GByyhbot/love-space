package cn.iepose.lovespace.love_space

import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.util.Log
import com.pravera.flutter_foreground_task.PreferencesKey

internal object LocationRecoveryDiagnostics {
    private const val TAG = "LocationRecovery"
    @Volatile private var previousExit: Map<String, Any?> = emptyMap()
    @Volatile private var lastWatchdog: Map<String, Any?> = emptyMap()

    fun recordPluginState(context: Context, source: String) {
        runCatching {
            val status = context.getSharedPreferences(
                PreferencesKey.FOREGROUND_SERVICE_STATUS_PREFS, Context.MODE_PRIVATE,
            )
            val options = context.getSharedPreferences(
                PreferencesKey.FOREGROUND_TASK_OPTIONS_PREFS, Context.MODE_PRIVATE,
            )
            val action = status.getString(PreferencesKey.FOREGROUND_SERVICE_ACTION, null)
            val callbackPresent = options.contains(PreferencesKey.CALLBACK_HANDLE)
            Log.i(TAG, "pluginState source=$source action=${action ?: "<absent>"} callbackPresent=$callbackPresent")
        }.onFailure {
            Log.w(TAG, "pluginState source=$source readError=${it.javaClass.simpleName}")
        }
    }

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

    @Volatile private var fgsChecks: Map<String, Boolean> = emptyMap()
    @Volatile private var fgsOutcome: String? = null
    @Volatile private var resumeBranch: String? = null

    fun recordFgsChecks(fine: Boolean, background: Boolean) {
        fgsChecks = mapOf("fine" to fine, "background" to background)
        fgsOutcome = null
        Log.i(TAG, "fgs permissionChecks=$fgsChecks")
    }

    fun recordFgsOutcome(outcome: String) {
        fgsOutcome = outcome
        Log.i(TAG, "fgs outcome=$outcome")
    }

    fun recordResumeBranch(branch: String) {
        resumeBranch = branch
        Log.i(TAG, "native resume branch=$branch")
    }

    fun snapshot(lastCallbackAtMs: Long, lastUploadAtMs: Long) = mapOf(
        "previousExit" to previousExit,
        "fgsPermissionChecks" to fgsChecks,
        "fgsOutcome" to fgsOutcome,
        "resumeBranch" to resumeBranch,
        "lastWatchdog" to lastWatchdog,
        "lastCallbackAtMs" to lastCallbackAtMs,
        "lastUploadAtMs" to lastUploadAtMs,
    )
}
