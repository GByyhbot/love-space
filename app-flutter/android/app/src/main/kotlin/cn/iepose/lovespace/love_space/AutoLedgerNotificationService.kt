package cn.iepose.lovespace.love_space

import android.app.Notification
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification

/**
 * 自动记账通知监听服务：
 * 监听微信、支付宝、云闪付、银行 App / 短信、美团/淘宝/抖音代付消费通知，
 * 与无障碍屏幕识别共用同一份 AutoLedgerStore 防重队列，避免同一笔订单重复记账。
 */
class AutoLedgerNotificationService : NotificationListenerService() {

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        if (!AutoLedgerStore.isEnabled(this)) return
        val pkg = sbn.packageName ?: return
        if (pkg == applicationContext.packageName) return

        val extras = sbn.notification?.extras ?: return
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()?.trim() ?: ""
        val text = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()?.trim()
            ?: extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()?.trim()
            ?: ""
        if (title.isEmpty() && text.isEmpty()) return

        val parsed = AutoLedgerParser.parseNotification(pkg, title, text) ?: return
        val saved = AutoLedgerStore.recordOrMerge(this, parsed) ?: return
        AutoLedgerChannel.emitCaptured(this, saved)
    }
}
