package cn.iepose.lovespace.love_space

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.widget.RemoteViews
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Android 桌面小组件（4×2 可缩放）：展示空间名称、相恋天数与对方最新状态/每日一句。
 * 数据由 Flutter 首页通过 `love_space/home_widget` 通道实时写入 SharedPreferences 并刷新。
 */
class LoveSpaceWidgetProvider : AppWidgetProvider() {
    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        for (appWidgetId in appWidgetIds) {
            updateOne(context, appWidgetManager, appWidgetId)
        }
    }

    companion object {
        private const val PREFS = "love_space_home_widget"
        private const val KEY_SPACE = "space_name"
        private const val KEY_DAYS = "days_text"
        private const val KEY_STATUS = "status_text"

        fun saveAndRefresh(
            context: Context,
            spaceName: String,
            daysText: String,
            statusText: String,
        ) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            prefs.edit()
                .putString(KEY_SPACE, spaceName)
                .putString(KEY_DAYS, daysText)
                .putString(KEY_STATUS, statusText)
                .apply()

            val manager = AppWidgetManager.getInstance(context)
            val component = ComponentName(context, LoveSpaceWidgetProvider::class.java)
            val ids = manager.getAppWidgetIds(component)
            for (id in ids) {
                updateOne(context, manager, id)
            }
        }

        fun clearAndRefresh(context: Context) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            prefs.edit().clear().apply()
            val manager = AppWidgetManager.getInstance(context)
            val component = ComponentName(context, LoveSpaceWidgetProvider::class.java)
            val ids = manager.getAppWidgetIds(component)
            for (id in ids) {
                updateOne(context, manager, id)
            }
        }

        private fun updateOne(
            context: Context,
            manager: AppWidgetManager,
            appWidgetId: Int,
        ) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val space = prefs.getString(KEY_SPACE, null)?.takeIf { it.isNotBlank() } ?: "我们的空间"
            val days = prefs.getString(KEY_DAYS, null)?.takeIf { it.isNotBlank() } ?: "我们的每一天"
            val status = prefs.getString(KEY_STATUS, null)?.takeIf { it.isNotBlank() } ?: "一半是生活，一半是你。"

            val views = RemoteViews(context.packageName, R.layout.love_space_widget)
            views.setTextViewText(R.id.tv_space_name, space)
            views.setTextViewText(R.id.tv_days, days)
            views.setTextViewText(R.id.tv_status, status)

            val launchIntent = Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP
            }
            val pending = PendingIntent.getActivity(
                context,
                0,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            views.setOnClickPendingIntent(R.id.widget_root, pending)
            manager.updateAppWidget(appWidgetId, views)
        }
    }
}

object HomeWidgetChannel {
    private const val CHANNEL = "love_space/home_widget"

    fun register(messenger: BinaryMessenger, context: Context) {
        val appContext = context.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "update" -> {
                    val spaceName = call.argument<String>("spaceName")?.trim().orEmpty()
                    val daysText = call.argument<String>("daysText")?.trim().orEmpty()
                    val statusText = call.argument<String>("statusText")?.trim().orEmpty()
                    try {
                        LoveSpaceWidgetProvider.saveAndRefresh(
                            appContext,
                            spaceName,
                            daysText,
                            statusText,
                        )
                        result.success(true)
                    } catch (_: Throwable) {
                        result.success(false)
                    }
                }
                "clear" -> {
                    try {
                        LoveSpaceWidgetProvider.clearAndRefresh(appContext)
                        result.success(true)
                    } catch (_: Throwable) {
                        result.success(false)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }
}
