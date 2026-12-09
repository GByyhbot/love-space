package cn.iepose.lovespace.love_space

import android.accessibilityservice.AccessibilityService
import android.os.Handler
import android.os.Looper
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo

/**
 * 自动记账无障碍服务（防饥饿节流 + 尾沿补扫 + 多窗口遍历）：
 * - 修复纯尾沿防抖在支付成功页动画/倒计时持续刷新时“永不触发”的饥饿问题：
 *   距离上次扫描 >= 450ms 时立即扫描；否则最多只排一次延迟补扫（不无限重置）；
 * - 窗口切换时额外在 +900ms 补扫一次覆盖 WebView 异步加载；
 * - 兼容 event.packageName 为空或系统弹窗时回退检查 rootInActiveWindow.packageName。
 */
class AutoLedgerAccessibilityService : AccessibilityService() {

    private val mainHandler = Handler(Looper.getMainLooper())
    private var pendingPkg: String = ""
    private var lastScanExecMs: Long = 0L
    private var trailingScheduled: Boolean = false

    private val scanRunnable = Runnable {
        trailingScheduled = false
        performScan(pendingPkg)
    }
    private val lateScanRunnable = Runnable {
        performScan(pendingPkg)
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        if (!AutoLedgerStore.isEnabled(this)) return

        var pkg = event.packageName?.toString() ?: ""
        if (pkg !in AutoLedgerParser.WATCHED_PACKAGES) {
            val activePkg = rootInActiveWindow?.packageName?.toString() ?: ""
            if (activePkg in AutoLedgerParser.WATCHED_PACKAGES) {
                pkg = activePkg
            } else {
                return
            }
        }

        pendingPkg = pkg
        val nowMs = System.currentTimeMillis()
        val elapsed = nowMs - lastScanExecMs

        if (elapsed >= 450L) {
            // 超过 450ms 立即扫描（绝不被支付页动画/倒计时饿死）
            mainHandler.removeCallbacks(scanRunnable)
            trailingScheduled = false
            performScan(pkg)
        } else if (!trailingScheduled) {
            // 只排一次尾沿补扫，不反复推迟
            trailingScheduled = true
            mainHandler.postDelayed(scanRunnable, 450L - elapsed)
        }

        if (event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
            mainHandler.removeCallbacks(lateScanRunnable)
            mainHandler.postDelayed(lateScanRunnable, 900L)
        }
    }

    override fun onInterrupt() {
        mainHandler.removeCallbacks(scanRunnable)
        mainHandler.removeCallbacks(lateScanRunnable)
        trailingScheduled = false
    }

    override fun onDestroy() {
        mainHandler.removeCallbacks(scanRunnable)
        mainHandler.removeCallbacks(lateScanRunnable)
        trailingScheduled = false
        super.onDestroy()
    }

    private fun performScan(pkg: String) {
        if (pkg.isEmpty() || !AutoLedgerStore.isEnabled(this)) return
        lastScanExecMs = System.currentTimeMillis()

        val texts = ArrayList<String>(128)
        val seenRoots = HashSet<Int>()

        rootInActiveWindow?.let { root ->
            seenRoots.add(System.identityHashCode(root))
            try {
                collectTexts(root, texts, 0)
            } finally {
                safeRecycle(root)
            }
        }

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
        val outcome = AutoLedgerParser.parseScreenNodesWithReason(pkg, texts)
        AutoLedgerStore.recordDiagnostic(this, pkg, outcome.diagnostic)
        val parsed = outcome.item ?: return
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
