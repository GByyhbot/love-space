package cn.iepose.lovespace.love_space

import android.content.pm.PackageManager

/**
 * fix7 静止心跳的**纯决策**（不碰 Android API，JVM 单测直接覆盖）。
 *
 * 抽出来的理由：真正的风险不在四则运算，而在「判定条件写错/漏一条」——
 * 旧实现就是门控写进 onLocation 且 `heartbeat` 变量置后无人消费，导致
 * 去重把心跳点全杀了。把这几条判定集中成纯函数，单测能锁住：
 * · 满窗口才出点（防双发）
 * · 运行中且静止才出点（停止/恢复行进即收摊）
 * · 连续 N 次静止才进 stillMode（且不重复挂表）
 *
 * **不被单测覆盖的部分**（回执已注明）：AlarmManager 在真机 Doze 下是否
 * 准时触发、动态接收器是否收到广播——这两条只能真机 `dumpsys deviceidle`
 * + logcat 实测，JVM 单测无法证明。
 */
internal object HeartbeatGate {
    /** 心跳窗口（5 min）。生产侧 `STILL_HEARTBEAT_MS` 引用此值，改参只改这里。 */
    const val HEARTBEAT_MS = 5 * 60_000L

    /** 连续多少次「位移 <25 m」判定进入静止。 */
    const val STILL_CONFIRM_TIMES = 3

    /** 锚点已过时最早多久后触发（防立刻连打）。 */
    const val MIN_ARM_DELAY_MS = 1_000L

    /** 距上次上报是否已满一个心跳窗口（定时器与回调两路共用，先到者为准）。 */
    fun due(
        nowElapsed: Long,
        lastSentAtElapsed: Long,
        windowMs: Long = HEARTBEAT_MS,
    ): Boolean = nowElapsed - lastSentAtElapsed >= windowMs

    /** 是否进入静止态（已静止不重复触发，避免重复挂表）。 */
    fun shouldEnterStill(
        stillCount: Int,
        alreadyStill: Boolean,
        confirmTimes: Int = STILL_CONFIRM_TIMES,
    ): Boolean = !alreadyStill && stillCount >= confirmTimes

    /** 是否已有可复用定位（acc≤50 入点定位 或 latest 快照）——无历史不挂表。 */
    fun hasHistory(hasAccepted: Boolean, hasSent: Boolean): Boolean = hasAccepted || hasSent

    /** fix8 持续兜底：只要采集中且已有历史定位就一直挂表（不再要求 stillMode）。 */
    fun shouldArm(running: Boolean, hasHistory: Boolean): Boolean = running && hasHistory

    /** tick 的退出条件：采集已停（开关关闭 / 422 自愈 / stop）→ 收摊。 */
    fun shouldEndArm(running: Boolean): Boolean = !running

    /** tick 是否该产点：运行中 + 有历史 + 满窗口（三条全真）。 */
    fun shouldEmitOnTick(running: Boolean, hasHistory: Boolean, due: Boolean): Boolean =
        running && hasHistory && due

    /**
     * 下一次挂表的目标时刻（elapsed）：**恒以 `lastSentAt + 窗口` 为锚点**，
     * 不按 tick 时刻累加（否则每次 tick 都把下一次推后 5 min，漂移累积）；
     * 锚点已过去则取 `now + MIN_ARM_DELAY_MS` 立刻补一跳。
     */
    fun nextArmAt(
        nowElapsed: Long,
        lastSentAtElapsed: Long,
        windowMs: Long = HEARTBEAT_MS,
        minDelayMs: Long = MIN_ARM_DELAY_MS,
    ): Long {
        val anchor = lastSentAtElapsed + windowMs
        val earliest = nowElapsed + minDelayMs
        return if (anchor > earliest) anchor else earliest
    }

    /**
     * 心跳点能否入轨迹（acc 口径）：只接受 acc ≤ [accLatestOnlyM] 的来源定位，
     * 50–100 的定位只许保鲜 latest，不许拿来造轨迹点。
     */
    fun heartbeatSourceAllowed(acc: Double, accLatestOnlyM: Double = 50.0): Boolean =
        acc <= accLatestOnlyM
}

internal object PermissionRequestGate {
    private const val PERM_FINE = "android.permission.ACCESS_FINE_LOCATION"
    private const val PERM_BG = "android.permission.ACCESS_BACKGROUND_LOCATION"
    private const val PERM_POST_NOTIF = "android.permission.POST_NOTIFICATIONS"
    private const val GRANT = PackageManager.PERMISSION_GRANTED

    /**
     * B2：按请求码判断系统弹窗实际是否授予所需核心权限。
     * - 2871（定位）：Android 12+/HyperOS 仅选「大致位置」(coarse only) 时 fine 仍为 DENIED，必须返回 false。
     * - 2872（后台定位）：须 `ACCESS_BACKGROUND_LOCATION` 授权。
     * - 2873（通知）：须 `POST_NOTIFICATIONS` 授权。
     */
    fun isGranted(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (grantResults.isEmpty()) return false
        fun permAt(targetPerm: String, fallbackIdx: Int): Boolean {
            val idx = permissions.indexOf(targetPerm)
            val i = if (idx >= 0) idx else fallbackIdx
            return i in grantResults.indices && grantResults[i] == GRANT
        }
        return when (requestCode) {
            2871 -> permAt(PERM_FINE, 0)
            2872 -> permAt(PERM_BG, 0)
            2873 -> permAt(PERM_POST_NOTIF, 0)
            else -> false
        }
    }
}

/**
 * fix8 flush 纯决策（JVM 单测覆盖）：单飞开关与 `accepted` 解析。
 *
 * 单飞的意义：旧实现每次入队 ≥5 条就 spawn 一个上报线程，多个线程取同一批，
 * 各自 2xx 后都累加计数 → 「已报」虚高。这里把「能不能开跑」「收尾要不要补发」
 * 「怎么读 accepted」三条判定抽成纯函数，避免以后再被随手改坏。
 */
internal object FlushGate {
    // 空响应、代理错误页或越界计数不能确认送达。accepted=0 是合法幂等回执。
    fun confirmedCount(ok: Any?, accepted: Any?, batchSize: Int): Int? {
        if (ok != true) return null
        val count = when (accepted) {
            is Int, is Long, is String -> accepted.toString().toIntOrNull()
            else -> null
        }
        return count?.takeIf { it in 0..batchSize }
    }

    /** 无在途请求才允许开跑。 */
    fun canStart(flushing: Boolean): Boolean = !flushing

    /**
     * 收尾后是否补发一轮：有尾随请求 **且本次成功** **且仍在采集**。
     * 失败不补发——无网时立即重试等于空转打点，交给下一个 tick/回调。
     */
    fun shouldTailFlush(pending: Boolean, succeeded: Boolean, running: Boolean): Boolean =
        pending && succeeded && running

    /**
     * 解析 `POST /api/peer/location` 响应的 `accepted`
     * （`app/main.py:1852` → `{'ok': True, 'accepted': <int>}`）。
     *
     * **刻意不用 `org.json.JSONObject`**：本对象是 JVM 单测的目标，而 android.jar
     * 在单测里是 Stub——`JSONObject` 未配置 `returnDefaultValues` 时直接抛
     * `Stub!`、配置后又返回 null，两种情况都会让「解析正确性」在无真机环境下
     * 根本验证不了（CI 也跑不出结论）。响应形状由本仓后端固定（单个整数键），
     * 这里按 `"accepted"` 后的数字做严格提取：
     * 空体 / 非 JSON / 缺字段 / 负数 / 非数字一律 0，绝不抛异常。
     */
    fun parseAccepted(body: String?): Int {
        if (body.isNullOrBlank()) return 0
        val key = "\"accepted\""
        val start = body.indexOf(key)
        if (start < 0) return 0
        var j = start + key.length
        // 跳过 `:` 与空白（不同 JSON 序列化器的分隔符风格不同，均容忍）
        while (j < body.length && (body[j] == ':' || body[j].isWhitespace())) j++
        val sb = StringBuilder()
        while (j < body.length) {
            val c = body[j]
            if (c == '-' || c.isDigit() || c == '"') {
                if (c != '"') sb.append(c)
                j++
            } else {
                break
            }
        }
        val n = sb.toString().toIntOrNull() ?: return 0
        return if (n > 0) n else 0
    }
}

/**
 * 2.8.7 状态事件的判定口径（纯函数，JVM 单测可覆盖）。
 *
 * 抽出来的理由：阈值/防抖是这段逻辑里唯一"会算错"的部分，埋在 BroadcastReceiver
 * 里就只能靠真机试；抽成顶层 object 后与 Dart 侧 state_aggregator.dart 一一对应。
 */
internal object StateGates {
    const val BATTERY_DELTA = 2
    const val BATTERY_MIN_INTERVAL_MS = 60_000L
    const val NET_MIN_INTERVAL_MS = 30_000L
    const val SSID_COOLDOWN_MS = 5 * 60_000L
    const val UNLOCK_WINDOW_MS = 10 * 60_000L

    /**
     * 电量是否该上报。
     *
     * 关键：`moved` 与**上次已报值**比（不是上次读数）——逐 1% 的读数如果跟读数
     * 比永远攒不到 2%；防抖窗口内被压住时也不更新已报值，变化不会丢。
     */
    fun battery(
        level: Int,
        chargingFlag: Int,
        emittedLevel: Int,
        seenCharging: Int,
        lastEmitMs: Long,
        nowMs: Long,
    ): Boolean {
        if (level < 0 || level > 100) return false
        val flipped = seenCharging >= 0 && seenCharging != chargingFlag
        val moved = emittedLevel < 0 || kotlin.math.abs(level - emittedLevel) >= BATTERY_DELTA
        if (!flipped && !moved) return false
        if (lastEmitMs > 0L && nowMs - lastEmitMs < BATTERY_MIN_INTERVAL_MS) return false
        return true
    }

    /** 网络是否该上报：类型变化即报；纯 SSID 抖动走 5min 冷却；整体 30s 防抖。 */
    fun net(
        type: String,
        ssid: String,
        lastType: String,
        lastSsid: String,
        lastEmitMs: Long,
        ssidLastEmitMs: Long,
        nowMs: Long,
    ): Boolean {
        if (type !in setOf("wifi", "cell", "none")) return false
        val first = lastType.isEmpty()
        val typeChanged = !first && lastType != type
        val ssidChanged = type == "wifi" && lastSsid.isNotEmpty() && lastSsid != ssid
        // 从「断网」恢复：必报（否则切网被 30s 防抖吞掉）
        val recoveredFromNone = lastType == "none" && type != "none"
        // Wi-Fi 初连时 SSID 常先给空串：空 → 非空必须补发一次真实 SSID
        val ssidResolved = type == "wifi" && lastType == "wifi" &&
            lastSsid.isEmpty() && ssid.isNotEmpty()
        if (!first && !typeChanged && !ssidChanged && !ssidResolved && !recoveredFromNone) {
            return false
        }
        if (ssidChanged && !typeChanged && !recoveredFromNone && ssidLastEmitMs > 0L &&
            nowMs - ssidLastEmitMs < SSID_COOLDOWN_MS) return false
        if (!recoveredFromNone && !ssidResolved && lastEmitMs > 0L &&
            nowMs - lastEmitMs < NET_MIN_INTERVAL_MS) return false
        return true
    }

    fun unlockDue(count: Int, windowStartMs: Long, nowMs: Long): Boolean =
        count > 0 && windowStartMs > 0L && nowMs - windowStartMs >= UNLOCK_WINDOW_MS

    fun screenSessionSec(startedAtMs: Long, nowMs: Long): Int {
        // 只把负数当「无会话」：0 是合法时间戳（测试与冷启动），用它当哨兵会
        // 把 0→120s 的真实会话算成 0（本单测第一版就是这么红的）。
        if (startedAtMs < 0L) return 0
        return ((nowMs - startedAtMs) / 1000L).toInt()
    }
}
