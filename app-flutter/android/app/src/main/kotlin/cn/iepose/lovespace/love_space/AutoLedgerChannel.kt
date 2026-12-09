package cn.iepose.lovespace.love_space

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.app.NotificationCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Flutter ↔ Android 原生自动记账桥接：
 * - MethodChannel: `auto_ledger/native`
 * - EventChannel:  `auto_ledger/events`
 */
object AutoLedgerChannel {
    private const val METHOD_CHANNEL = "auto_ledger/native"
    private const val EVENT_CHANNEL = "auto_ledger/events"
    private const val NOTIFY_CHANNEL_ID = "love_auto_ledger_capture"
    private const val NOTIFY_BASE_ID = 42010

    private val mainHandler = Handler(Looper.getMainLooper())
    @Volatile
    private var eventSink: EventChannel.EventSink? = null

    fun register(messenger: BinaryMessenger, context: Context) {
        val appCtx = context.applicationContext
        MethodChannel(messenger, METHOD_CHANNEL).setMethodCallHandler { call, result ->
            handleCall(appCtx, call, result)
        }
        EventChannel(messenger, EVENT_CHANNEL).setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
            }

            override fun onCancel(arguments: Any?) {
                eventSink = null
            }
        })
    }

    private fun handleCall(ctx: Context, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "getStatus" -> {
                result.success(mapOf(
                    "enabled" to AutoLedgerStore.isEnabled(ctx),
                    "autoCommit" to AutoLedgerStore.isAutoCommit(ctx),
                    "defaultScope" to AutoLedgerStore.defaultScope(ctx),
                    "accessibilityEnabled" to isAccessibilityEnabled(ctx),
                    "notificationEnabled" to isNotificationListenerEnabled(ctx),
                    "pendingCount" to AutoLedgerStore.getPending(ctx).size,
                    "lastEventPkg" to AutoLedgerStore.lastEventPkg(ctx),
                    "lastEventAt" to (AutoLedgerStore.lastEventAt(ctx) / 1000.0),
                    "lastDiag" to AutoLedgerStore.lastDiag(ctx),
                ))
            }
            "setConfig" -> {
                val enabled = call.argument<Boolean>("enabled")
                val autoCommit = call.argument<Boolean>("autoCommit")
                val defaultScope = call.argument<String>("defaultScope")
                AutoLedgerStore.setConfig(ctx, enabled, autoCommit, defaultScope)
                result.success(true)
            }
            "openAccessibilitySettings" -> {
                val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                ctx.startActivity(intent)
                result.success(true)
            }
            "openNotificationListenerSettings" -> {
                val intent = Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                ctx.startActivity(intent)
                result.success(true)
            }
            "getPending" -> {
                result.success(AutoLedgerStore.getPending(ctx).map { it.toMap() })
            }
            "removePending" -> {
                val id = call.argument<String>("id") ?: ""
                if (id.isNotEmpty()) AutoLedgerStore.removePending(ctx, id)
                result.success(true)
            }
            "clearPending" -> {
                AutoLedgerStore.clearPending(ctx)
                result.success(true)
            }
            "parseText" -> {
                val text = call.argument<String>("text") ?: ""
                val parsed = AutoLedgerParser.parseFreeText(text)
                result.success(parsed?.toMap())
            }
            else -> result.notImplemented()
        }
    }

    fun emitCaptured(ctx: Context, item: ParsedAutoLedger) {
        val sink = eventSink
        if (sink != null) {
            mainHandler.post {
                try {
                    eventSink?.success(item.toMap())
                } catch (_: Exception) {
                }
            }
        }
        showCaptureNotification(ctx, item)
    }

    private fun showCaptureNotification(ctx: Context, item: ParsedAutoLedger) {
        try {
            val nm = ctx.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager ?: return
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val ch = NotificationChannel(
                    NOTIFY_CHANNEL_ID,
                    "自动记账提醒",
                    NotificationManager.IMPORTANCE_DEFAULT,
                ).apply {
                    description = "捕获到新的消费或代付订单时提醒确认记账"
                }
                nm.createNotificationChannel(ch)
            }
            val launch = ctx.packageManager.getLaunchIntentForPackage(ctx.packageName)?.apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                putExtra("open_page", "ledger")
            }
            val pi = if (launch != null) {
                PendingIntent.getActivity(
                    ctx,
                    NOTIFY_BASE_ID,
                    launch,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
            } else null

            val modeLabel = when (item.payMode) {
                "meituan_daifu" -> "美团代付"
                "taobao_daifu" -> "淘宝帮付"
                "douyin_daifu" -> "抖音帮付"
                "other_daifu" -> "好友代付"
                else -> "自动记账"
            }
            val title = "$modeLabel · ¥${"%.2f".format(item.amount)}"
            val body = buildString {
                if (item.content.isNotEmpty()) append(item.content)
                else append(item.category)
                if (item.orderNo.isNotEmpty()) append("（单号 ${item.orderNo.takeLast(6)}）")
            }
            val notif = NotificationCompat.Builder(ctx, NOTIFY_CHANNEL_ID)
                .setSmallIcon(R.mipmap.ic_launcher)
                .setContentTitle(title)
                .setContentText(body)
                .setAutoCancel(true)
                .setContentIntent(pi)
                .build()
            nm.notify(NOTIFY_BASE_ID + (item.id.hashCode() and 0x7FFF), notif)
        } catch (_: Exception) {
        }
    }

    fun isAccessibilityEnabled(ctx: Context): Boolean {
        val enabled = Settings.Secure.getString(
            ctx.contentResolver,
            Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
        ) ?: return false
        val expected = ComponentName(ctx, AutoLedgerAccessibilityService::class.java).flattenToString()
        val shortName = ComponentName(ctx, AutoLedgerAccessibilityService::class.java).flattenToShortString()
        return enabled.split(':').any { it.equals(expected, ignoreCase = true) || it.equals(shortName, ignoreCase = true) }
    }

    fun isNotificationListenerEnabled(ctx: Context): Boolean {
        val enabled = Settings.Secure.getString(
            ctx.contentResolver,
            "enabled_notification_listeners",
        ) ?: return false
        val expected = ComponentName(ctx, AutoLedgerNotificationService::class.java).flattenToString()
        val shortName = ComponentName(ctx, AutoLedgerNotificationService::class.java).flattenToShortString()
        return enabled.split(':').any { it.equals(expected, ignoreCase = true) || it.equals(shortName, ignoreCase = true) }
    }
}
