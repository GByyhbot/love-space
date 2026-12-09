package cn.iepose.lovespace.love_space

import android.accessibilityservice.AccessibilityService
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo

/**
 * 自动记账无障碍服务：
 * 仅在用户开启自动记账且位于受支持的支付/电商 App（微信/支付宝/美团/淘宝/抖音等）时，
 * 扫描当前窗口可见文本节点，识别支付成功/代付成功/订单详情中的金额、订单号、商品内容与代付类型。
 */
class AutoLedgerAccessibilityService : AccessibilityService() {

    private var lastScanMs = 0L

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null) return
        if (!AutoLedgerStore.isEnabled(this)) return
        val pkg = event.packageName?.toString() ?: return
        if (pkg !in AutoLedgerParser.WATCHED_PACKAGES) return

        val nowMs = System.currentTimeMillis()
        if (nowMs - lastScanMs < 400L) return
        lastScanMs = nowMs

        val root = rootInActiveWindow ?: return
        val texts = ArrayList<String>(64)
        try {
            collectTexts(root, texts, 0)
        } finally {
            try {
                root.recycle()
            } catch (_: Exception) {
            }
        }
        if (texts.size < 2) return

        val parsed = AutoLedgerParser.parseScreenNodes(pkg, texts) ?: return
        val saved = AutoLedgerStore.recordOrMerge(this, parsed) ?: return
        AutoLedgerChannel.emitCaptured(this, saved)
    }

    override fun onInterrupt() {
        // no-op
    }

    private fun collectTexts(node: AccessibilityNodeInfo?, out: MutableList<String>, depth: Int) {
        if (node == null || depth > 14 || out.size >= 160) return
        node.text?.toString()?.trim()?.takeIf { it.isNotEmpty() }?.let { out.add(it) }
        node.contentDescription?.toString()?.trim()?.takeIf { it.isNotEmpty() && it != node.text?.toString()?.trim() }
            ?.let { out.add(it) }
        val count = node.childCount
        for (i in 0 until count) {
            if (out.size >= 160) break
            val child = node.getChild(i) ?: continue
            try {
                collectTexts(child, out, depth + 1)
            } finally {
                try {
                    child.recycle()
                } catch (_: Exception) {
                }
            }
        }
    }
}
