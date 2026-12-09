package cn.iepose.lovespace.love_space

import android.accessibilityservice.AccessibilityService
import android.os.Handler
import android.os.Looper
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo

/**
 * 自动记账无障碍服务（参考 AutoAccounting / Lite_Bookkeeping 稳定捕获范式）：
 * 1. 使用尾沿防抖（320ms）替代前沿丢弃：避免页面切换骨架屏抢占时间片、真正渲染完的订单详情被吞掉；
 * 2. 窗口切换时额外在 +900ms 补扫一次，覆盖微信/支付宝/美团/淘宝/抖音 WebView 异步加载订单详情；
 * 3. 同时遍历 rootInActiveWindow 与所有 TYPE_APPLICATION 交互窗口（弹窗/半屏支付层），深度上限 30、节点上限 400；
 * 4. 监听滚动事件（typeViewScrolled）：向下滑露出订单编号时自动补全原记录，不重复记账。
 */
class AutoLedgerAccessibilityService : AccessibilityService() {

    private val mainHandler = Handler(Looper.getMainLooper())
    private var pendingPkg: String = ""
    private val scanRunnable = Runnable { performScan(pendingPkg) }
    private val lateScanRunnable = Runnable { performScan(pendingPkg) }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        if (!AutoLedgerStore.isEnabled(this)) return
        val pkg = event.packageName?.toString() ?: return
        if (pkg !in AutoLedgerParser.WATCHED_PACKAGES) return

        pendingPkg = pkg
        AutoLedgerStore.recordHeartbeat(this, pkg)

        mainHandler.removeCallbacks(scanRunnable)
        mainHandler.postDelayed(scanRunnable, 320L)

        if (event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            mainHandler.removeCallbacks(lateScanRunnable)
            mainHandler.postDelayed(lateScanRunnable, 950L)
        }
    }

    override fun onInterrupt() {
        mainHandler.removeCallbacks(scanRunnable)
        mainHandler.removeCallbacks(lateScanRunnable)
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(scanRunnable)
        mainHandler.removeCallbacks(lateScanRunnable)
        super.onDestroy()
    }

    private fun performScan(pkg: String) {
        if (pkg.isEmpty() || !AutoLedgerStore.isEnabled(this)) return
        val texts = ArrayList<String>(128)
        val seenRoots = HashSet<Int>()

        // 1. 主活动窗口
        rootInActiveWindow?.let { root ->
            seenRoots.add(System.identityHashCode(root))
            try {
                collectTexts(root, texts, 0)
            } finally {
                safeRecycle(root)
            }
        }

        // 2. 其他应用交互窗口（支付弹窗、底部半屏代付卡片、WebView 浮层）
        try {
            val winList = windows
            if (winList != null) {
                for (w in winList) {
                    if (w.type != AccessibilityWindowInfo.TYPE_APPLICATION) continue
                    val root = w.root ?: continue
                    val rootPkg = root.packageName?.toString() ?: ""
                    if (rootPkg.isNotEmpty() && rootPkg != pkg && rootPkg !in AutoLedgerParser.WATCHED_PACKAGES) {
                        safeRecycle(root)
                        continue
                    }
                    if (!seenRoots.add(System.identityHashCode(root))) {
                        safeRecycle(root)
                        continue
                    }
                    try {
                        collectTexts(root, texts, 0)
                    } finally {
                        safeRecycle(root)
                    }
                }
            }
        } catch (_: Exception) {
        }

        if (texts.size < 2) return
        val parsed = AutoLedgerParser.parseScreenNodes(pkg, texts) ?: return
        val saved = AutoLedgerStore.recordOrMerge(this, parsed) ?: return
        AutoLedgerChannel.emitCaptured(this, saved)
    }

    private fun collectTexts(node: AccessibilityNodeInfo?, out: MutableList<String>, depth: Int) {
        if (node == null || depth > 30 || out.size >= 400) return
        val txt = node.text?.toString()?.trim()
        if (!txt.isNullOrEmpty()) out.add(txt)
        val desc = node.contentDescription?.toString()?.trim()
        if (!desc.isNullOrEmpty() && desc != txt) out.add(desc)
        val count = node.childCount
        for (i in 0 until count) {
            if (out.size >= 400) break
            val child = node.getChild(i) ?: continue
            try {
                collectTexts(child, out, depth + 1)
            } finally {
                safeRecycle(child)
            }
        }
    }

    private fun safeRecycle(node: AccessibilityNodeInfo) {
        try {
            node.recycle()
        } catch (_: Exception) {
        }
    }
}
