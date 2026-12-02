package cn.iepose.lovespace.love_space

/**
 * Pure place-formatting and re-geocode throttling rules for Android Geocoder results.
 * Separated from Android framework types so it runs directly on JVM unit tests.
 */
internal object PlaceFormatter {
    private val genericNames = setOf("", "中国", "中华人民共和国")

    fun formatAddress(
        adminArea: String?,
        locality: String?,
        subLocality: String?,
        thoroughfare: String?,
        featureName: String?,
        addressLine: String?,
    ): String {
        val parts = ArrayList<String>(3)
        fun addUnique(raw: String?) {
            val s = raw?.trim() ?: return
            if (s.isEmpty() || s in genericNames) return
            if (s.all { it.isDigit() || it == '.' || it == '-' || it == ',' || it == ' ' }) return
            if (parts.any { it == s || it.contains(s) || s.contains(it) }) return
            parts.add(s)
        }
        val loc = locality?.trim()?.takeIf { it.isNotEmpty() && it !in genericNames }
        val adm = adminArea?.trim()?.takeIf { it.isNotEmpty() && it !in genericNames }
        addUnique(loc ?: adm)
        addUnique(subLocality)
        addUnique(thoroughfare)
        if (parts.size < 3) {
            val feat = featureName?.trim()
            if (!feat.isNullOrEmpty() && !feat.all { it.isDigit() }) {
                addUnique(feat)
            }
        }
        var joined = parts.joinToString("")
        if (joined.isEmpty()) {
            val line = addressLine?.trim()?.removePrefix("中国")?.trim().orEmpty()
            if (line.isNotEmpty() && line !in genericNames) {
                joined = line
            }
        }
        joined = joined.trim()
        return if (joined.length > 24) joined.substring(0, 24) else joined
    }

    fun shouldRegeocode(
        lastLat: Double?,
        lastLng: Double?,
        lastAtMs: Long,
        lat: Double,
        lng: Double,
        nowMs: Long,
    ): Boolean {
        if (lastLat == null || lastLng == null || lastAtMs <= 0L) return true
        if (nowMs - lastAtMs >= 10 * 60_000L) return true
        val dLat = (lat - lastLat) * 111_320.0
        val avgLatRad = Math.toRadians((lat + lastLat) * 0.5)
        val dLng = (lng - lastLng) * 111_320.0 * kotlin.math.cos(avgLatRad)
        return kotlin.math.hypot(dLat, dLng) >= 150.0
    }
}

/**
 * 2.8.7 全量施工令 · 应用使用采集的**纯逻辑**（不碰 Android API，JVM 单测直测）。
 *
 * 原生侧只做「取事件 → 配对 → 折叠 → 脱敏 → 投递」，不做任何网络与存储
 * （上行仍在 Dart 的文件队列，红线 2/3 不变）。
 *
 * 🔴 会话配对必须**增量**：`UsageStatsManager.queryEvents` 是按游标拉的，
 * 一次拉取可能只有 PAUSED 没有 RESUMED（跨了上一次拉取）。所以「进行中的
 * 会话」要作为状态跨调用保存（进程内字段 + SharedPreferences），否则每次
 * 拉取都会丢一段会话。
 */
internal object UsageGates {

    /** 一条原始使用事件（RESUMED / PAUSED）。 */
    data class Raw(val pkg: String, val ts: Long, val resumed: Boolean)

    /** 一个已闭合的会话（end 必非空）。 */
    data class Session(val pkg: String, val start: Long, val end: Long) {
        val durSec: Long get() = (end - start) / 1000
    }

    /** 跨调用保留的「进行中会话」。 */
    data class Open(val pkg: String, val start: Long)

    data class PairResult(
        val sessions: List<Session>,
        val open: Open?,
        val maxTs: Long,
    )

    /** 事件值常量：RESUMED=1 / PAUSED=2 / STOPPED=23 / 亮灭屏=15,16 / 解锁=18。 */
    const val EVENT_RESUMED = 1
    const val EVENT_PAUSED = 2
    const val EVENT_SCREEN_INTERACTIVE = 15
    const val EVENT_SCREEN_NON_INTERACTIVE = 16
    const val EVENT_KEYGUARD_HIDDEN = 18
    const val EVENT_STOPPED = 23

    data class SystemEvent(val type: Int, val pkg: String, val ts: Long)

    data class ScreenWindow(val startSec: Double, val endSec: Double)

    data class DaySnapshotSession(
        val pkg: String,
        val app: String,
        val startSec: Double,
        val endSec: Double,
        val durSec: Int,
        val masked: Boolean,
    )

    data class AppDuration(
        val pkg: String,
        val app: String,
        val sec: Int,
        val masked: Boolean,
    )

    data class DaySnapshot(
        val day: String,
        val snapshotEndSec: Double,
        val screenSec: Int,
        val unlocks: Int,
        val foldedCount: Int,
        val screenWindows: List<ScreenWindow>,
        val apps: List<AppDuration>,
        val sessions: List<DaySnapshotSession>,
    )

    /**
     * C1 按日重构快照（纯函数，JVM 单测直测）：
     * 1. 用 `[dayStartMs - 6h, dayStartMs)` 预读推断 00:00 初始亮屏态与前台应用；
     * 2. 回放 `[dayStartMs, min(dayEndMs, nowMs)]` 事件流，灭屏强制闭合应用会话，
     *    自排除集合（自身/桌面/SystemUI）作为前台切换同样闭合前一个应用会话；
     * 3. 合并亮屏窗口并将全部窗口与会话双裁剪到 `[dayStartMs, snapshotEndMs]`；
     * 4. `KEYGUARD_HIDDEN` 计解锁，端侧按 `sensitivePkgs` 脱敏，`foldShort` 折叠 `<10s`。
     */
    fun reconstructDay(
        day: String,
        dayStartMs: Long,
        dayEndMs: Long,
        nowMs: Long,
        events: List<SystemEvent>,
        excludedPkgs: Set<String> = emptySet(),
        sensitivePkgs: Set<String> = emptySet(),
        foldShort: Boolean = true,
        labelResolver: (String) -> String = { it },
    ): DaySnapshot {
        val snapshotEndMs = minOf(dayEndMs, nowMs)
        if (snapshotEndMs <= dayStartMs) {
            return DaySnapshot(
                day = day,
                snapshotEndSec = maxOf(dayStartMs, snapshotEndMs) / 1000.0,
                screenSec = 0,
                unlocks = 0,
                foldedCount = 0,
                screenWindows = emptyList(),
                apps = emptyList(),
                sessions = emptyList(),
            )
        }

        val sorted = events.sortedBy { it.ts }
        val preReadFrom = dayStartMs - 6 * 3600_000L

        var preScreenOn: Boolean? = null
        var preAppPkg: String? = null
        for (e in sorted) {
            if (e.ts < preReadFrom) continue
            if (e.ts >= dayStartMs) break
            when (e.type) {
                EVENT_SCREEN_INTERACTIVE, EVENT_KEYGUARD_HIDDEN -> preScreenOn = true
                EVENT_SCREEN_NON_INTERACTIVE -> {
                    preScreenOn = false
                    preAppPkg = null
                }
                EVENT_RESUMED -> {
                    if (e.pkg in excludedPkgs) {
                        preAppPkg = null
                    } else if (e.pkg.isNotEmpty()) {
                        preAppPkg = e.pkg
                        if (preScreenOn == null) preScreenOn = true
                    }
                }
                EVENT_PAUSED, EVENT_STOPPED -> {
                    if (preAppPkg == e.pkg) preAppPkg = null
                }
            }
        }

        var screenStartMs: Long? = if (preScreenOn == true) dayStartMs else null
        var openApp: Open? = if (preScreenOn != false && preAppPkg != null) {
            Open(preAppPkg, dayStartMs)
        } else {
            null
        }

        val rawWindows = mutableListOf<Pair<Long, Long>>()
        val rawSessions = mutableListOf<Session>()
        var unlocks = 0

        fun closeApp(atMs: Long) {
            val cur = openApp ?: return
            if (atMs > cur.start) {
                rawSessions += Session(cur.pkg, cur.start, atMs)
            }
            openApp = null
        }

        fun closeScreen(atMs: Long) {
            closeApp(atMs)
            val s = screenStartMs
            if (s != null && atMs > s) {
                rawWindows += s to atMs
            }
            screenStartMs = null
        }

        for (e in sorted) {
            if (e.ts < dayStartMs || e.ts > snapshotEndMs) continue
            when (e.type) {
                EVENT_SCREEN_INTERACTIVE -> {
                    if (screenStartMs == null) screenStartMs = e.ts
                }
                EVENT_KEYGUARD_HIDDEN -> {
                    unlocks += 1
                    if (screenStartMs == null) screenStartMs = e.ts
                }
                EVENT_SCREEN_NON_INTERACTIVE -> closeScreen(e.ts)
                EVENT_RESUMED -> {
                    if (screenStartMs == null) screenStartMs = e.ts
                    if (e.pkg.isEmpty() || e.pkg in excludedPkgs) {
                        closeApp(e.ts)
                    } else if (openApp?.pkg != e.pkg) {
                        closeApp(e.ts)
                        openApp = Open(e.pkg, e.ts)
                    }
                }
                EVENT_PAUSED, EVENT_STOPPED -> {
                    if (openApp?.pkg == e.pkg) closeApp(e.ts)
                }
            }
        }
        closeScreen(snapshotEndMs)

        // 合并亮屏窗口并严格裁剪到 [dayStartMs, snapshotEndMs]
        val clippedWin = rawWindows
            .map { maxOf(dayStartMs, it.first) to minOf(snapshotEndMs, it.second) }
            .filter { it.second > it.first }
            .sortedBy { it.first }
        val mergedWin = mutableListOf<Pair<Long, Long>>()
        for ((s, e) in clippedWin) {
            if (mergedWin.isNotEmpty() && s <= mergedWin.last().second + 1000L) {
                val last = mergedWin.removeAt(mergedWin.lastIndex)
                mergedWin += last.first to maxOf(last.second, e)
            } else {
                mergedWin += s to e
            }
        }

        val screenWindows = mergedWin.map { ScreenWindow(it.first / 1000.0, it.second / 1000.0) }
        val screenSec = mergedWin.sumOf { Math.round((it.second - it.first) / 1000.0).toInt() }

        val sessionsOut = mutableListOf<DaySnapshotSession>()
        var foldedCount = 0
        val appAgg = linkedMapOf<String, Pair<String, Int>>() // pkg -> (appName, sec)
        val appMasked = hashMapOf<String, Boolean>()

        for (sess in rawSessions) {
            val sClip = maxOf(dayStartMs, sess.start)
            val eClip = minOf(snapshotEndMs, sess.end)
            if (eClip <= sClip) continue
            for ((ws, we) in mergedWin) {
                val a = maxOf(sClip, ws)
                val b = minOf(eClip, we)
                if (b <= a) continue
                val sec = Math.round((b - a) / 1000.0).toInt()
                if (sec <= 0) continue
                if (shouldDrop(sec.toLong(), foldShort)) {
                    foldedCount += 1
                    continue
                }
                val (mPkg, masked) = mask(sess.pkg, sensitivePkgs)
                val mApp = if (masked) MASK_APP else labelResolver(sess.pkg).ifBlank { sess.pkg }
                sessionsOut += DaySnapshotSession(
                    pkg = mPkg,
                    app = mApp,
                    startSec = a / 1000.0,
                    endSec = b / 1000.0,
                    durSec = sec,
                    masked = masked,
                )
                val cur = appAgg[mPkg]
                appAgg[mPkg] = mApp to ((cur?.second ?: 0) + sec)
                appMasked[mPkg] = (appMasked[mPkg] == true) || masked
            }
        }

        val appsOut = appAgg.entries
            .map { (pkg, pair) ->
                AppDuration(
                    pkg = pkg,
                    app = pair.first,
                    sec = pair.second,
                    masked = appMasked[pkg] == true,
                )
            }
            .sortedWith(compareByDescending<AppDuration> { it.sec }.thenBy { it.pkg })

        return DaySnapshot(
            day = day,
            snapshotEndSec = snapshotEndMs / 1000.0,
            screenSec = screenSec,
            unlocks = unlocks,
            foldedCount = foldedCount,
            screenWindows = screenWindows,
            apps = appsOut,
            sessions = sessionsOut,
        )
    }

    /**
     * 增量配对：接着 [open] 继续把 [events] 折成会话。
     *
     * 规矩：同包 RESUMED 不新开；换包 RESUMED 视为上一个会话在此时结束；
     * PAUSED 只关同包会话（别包 PAUSED 忽略，防系统乱序时误关）。
     */
    fun pairIncremental(open: Open?, events: List<Raw>): PairResult {
        var cur = open
        val out = mutableListOf<Session>()
        var maxTs = 0L
        for (e in events) {
            if (e.ts > maxTs) maxTs = e.ts
            if (e.resumed) {
                if (cur != null && cur.pkg == e.pkg) continue
                if (cur != null && e.ts > cur.start) {
                    out += Session(cur.pkg, cur.start, e.ts)
                }
                cur = Open(e.pkg, e.ts)
            } else {
                if (cur != null && cur.pkg == e.pkg) {
                    if (e.ts > cur.start) out += Session(cur.pkg, cur.start, e.ts)
                    cur = null
                }
            }
        }
        return PairResult(out, cur, maxTs)
    }

    /** 折叠口径：<10 秒的切换在 fold_short 开时端侧直接丢（不入队）。 */
    fun shouldDrop(sec: Long, foldShort: Boolean): Boolean = foldShort && sec < 10

    /** 脱敏：命中敏感清单 → 哨兵包名 + masked 标记（真实包名不出设备）。 */
    fun mask(pkg: String, sensitive: Set<String>): Pair<String, Boolean> =
        if (sensitive.contains(pkg)) MASK_PKG to true else pkg to false

    const val MASK_PKG = "masked.other"
    const val MASK_APP = "其他应用"

    /** 「正在使用」节流：换应用立刻发，同应用 ≥30 秒才再发。 */
    fun shouldEmitNow(
        lastPkg: String,
        lastMs: Long,
        pkg: String,
        now: Long,
        throttleMs: Long = 30_000L,
    ): Boolean = pkg != lastPkg || now - lastMs >= throttleMs

    /** 坐标网格化（street 档端侧先圆整，服务端再兜一次）。 */
    fun gridRound(v: Double, step: Double = 0.005): Double {
        if (v.isNaN() || v.isInfinite()) return v
        return Math.round(v / step) * step
    }

    /**
     * 游标推进：取「本批最大事件时刻」，但不越过 now；没有事件时保持不动
     * （避免空拉把游标推到未来导致漏事件）。
     */
    fun advanceCursor(prev: Long, maxTs: Long, now: Long): Long {
        val cap = now
        val next = if (maxTs > 0) maxTs else prev
        return if (next > cap) cap else next
    }

    /** 进程死亡后恢复的进行中会话：超过 [maxAgeMs] 直接丢弃（不许凭空造 6 小时会话）。 */
    fun sanitizeOpen(open: Open?, now: Long, maxAgeMs: Long = 6 * 3600_000L): Open? {
        if (open == null) return null
        if (open.start <= 0 || now - open.start > maxAgeMs) return null
        return open
    }
}
