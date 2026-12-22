package cn.iepose.lovespace.love_space

import android.app.AppOpsManager
import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.UserManager
import android.provider.Settings
import io.flutter.plugin.common.MethodChannel
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Locale
import java.util.TimeZone

/** 设备状态与使用统计共用策略和事件回传，独立于定位点队列和定位源。 */
internal class PeerDeviceReports(
    private val handler: Handler,
    private val channelName: String,
    private val contextProvider: () -> Context?,
    private val messengerProvider: () -> io.flutter.plugin.common.BinaryMessenger?,
    private val readNet: () -> String,
    private val readWifi: () -> String,
    private val fatal: (Context, String) -> Unit,
    private val log: (String) -> Unit,
) {
    private val appContext get() = contextProvider()
    private val stateMessenger get() = messengerProvider()

    var lastStateEmitMs = 0L
        private set
    var lastUsagePullMs = 0L
        private set
    var lastUsageEmitMs = 0L
        private set
    var lastUsageRawCount = 0
        private set
    var lastPolicySummary = ""
        private set
    private var appOff = false

    // ── 2.8.7 自动报备：设备状态采集（电量/网络/解锁/亮屏）─────────────
    //
    // 设计约束（详见 docs/auto-report-stage1-design.md §4）：
    // · 不新增任何 timer / 不建前台服务：全部挂在系统广播与 NetworkCallback 上；
    // · 采到的样本按阈值/窗口筛完后**只通过 MethodChannel 交给 Dart**，
    //   由既有文件队列做去重/毒丸/整批保留（不在这里另造一套上行）；
    // · toggleState(false) 注销全部接收器并清空窗口，**不 flush**（停采就停干净）。

    private var stateReceiver: BroadcastReceiver? = null
    private var stateNetCallback: ConnectivityManager.NetworkCallback? = null
    private var stateEnabled = false

    private var batEmittedLevel = -1
    private var batSeenCharging = -1
    private var batLastEmitMs = 0L
    private var netLastType = ""
    /**
     * 待发的「断网」事件：切网瞬间系统先给 onLost，2.5s 内若新网能力回调到达
     * 就取消它，避免把一次切换记成「断网→恢复」两条（傍晚批 1-2 采集侧缺陷 2）。
     */
    private val pendingNetLostRunnable = Runnable { onNetworkType("none", "") }
    private var netLastSsid = ""
    private var netLastEmitMs = 0L
    private var ssidLastEmitMs = 0L
    private var unlockWindowStartMs = 0L
    private var unlockCount = 0
    private var screenOnAtMs = 0L
    private var stateEmitted = 0

    private fun nowMs(): Long = System.currentTimeMillis()

    /** 状态事件投递给 Dart（入队与冲刷都在 Dart 侧，原生不碰网络）。 */
    private fun emitState(kind: String, payload: Map<String, Any?>) {
        val messenger = stateMessenger ?: return
        val invoke = Runnable {
            try {
                MethodChannel(messenger, channelName)
                    .invokeMethod("onStateSample", mapOf("kind" to kind, "payload" to payload))
                stateEmitted += 1
                lastStateEmitMs = nowMs()
            } catch (e: Exception) {
                log("emitState failed: ${e.message}") // 投递失败只记日志，不阻断采集
            }
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            invoke.run()
        } else {
            handler.post(invoke)
        }
    }

    @Synchronized
    fun toggleState(context: Context, enable: Boolean): Map<String, Any?> {
        val ctx = context.applicationContext ?: context
        stateRequested = enable
        if (!enable) {
            stopStateCollection()
            return mapOf("ok" to true, "detail" to stateStatus())
        }
        // 停用期间开关想开也不采（恢复由 applyPolicy 统一拉起）
        if (policyHalted) {
            return mapOf("ok" to false, "reason" to "halted",
                "detail" to stateStatus())
        }
        startStateCollection(ctx)
        return mapOf("ok" to (stateReceiver != null), "detail" to stateStatus())
    }

    fun stateStatus(): Map<String, Any?> = mapOf(
        "enabled" to stateEnabled,
        "emitted" to stateEmitted,
        "unlockPending" to unlockCount,
        "inScreenSession" to (screenOnAtMs > 0L))

    @Synchronized
    private fun startStateCollection(ctx: Context) {
        if (stateReceiver != null) return
        stateEnabled = true
        // 新建会话：清闸门基线（否则上次会话的旧值会让首次变化被判成"没变"）
        batEmittedLevel = -1
        batSeenCharging = -1
        batLastEmitMs = 0L
        netLastType = ""
        netLastSsid = ""
        netLastEmitMs = 0L
        ssidLastEmitMs = 0L
        unlockWindowStartMs = 0L
        unlockCount = 0
        val pm = ctx.getSystemService(Context.POWER_SERVICE) as? PowerManager
        screenOnAtMs = if (pm?.isInteractive == true) nowMs() else 0L

        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_BATTERY_CHANGED)
            addAction(Intent.ACTION_USER_PRESENT)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
        }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(c: Context?, intent: Intent?) {
                when (intent?.action) {
                    Intent.ACTION_BATTERY_CHANGED -> onBattery(intent)
                    Intent.ACTION_USER_PRESENT -> onUnlock()
                    Intent.ACTION_SCREEN_ON -> if (screenOnAtMs == 0L) screenOnAtMs = nowMs()
                    Intent.ACTION_SCREEN_OFF -> onScreenOff()
                }
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                ctx.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                ctx.registerReceiver(receiver, filter)
            }
            stateReceiver = receiver
            log("state receiver registered")
        } catch (e: Exception) {
            log("state receiver register failed: ${e.message}")
            fatal(ctx, "state receiver register failed: ${e.message}")
            stateEnabled = false
            return
        }
        // 网络回调：注册后系统会立刻回调一次当前网络 → 首次采样不丢
        try {
            val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val cb = object : ConnectivityManager.NetworkCallback() {
                override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
                    // 新网已就绪：取消待发的「断网」事件（切网瞬间 onLost 先到是常态）
                    handler.removeCallbacks(pendingNetLostRunnable)
                    onNetwork(caps)
                }
                override fun onLost(network: Network) {
                    // 延迟 2.5s：Wi-Fi↔蜂窝切换时 onLost 总先于新网能力回调，
                    // 立刻报 none 会吃掉 30s 防抖窗并把切换吞掉。
                    handler.removeCallbacks(pendingNetLostRunnable)
                    handler.postDelayed(pendingNetLostRunnable, 2500L)
                }
            }
            cm.registerDefaultNetworkCallback(cb)
            stateNetCallback = cb
            log("state network callback registered")
        } catch (e: Exception) {
            log("network callback register failed: ${e.message}")
            fatal(ctx, "network callback register failed: ${e.message}")
        }
    }

    @Synchronized
    private fun stopStateCollection() {
        stateEnabled = false
        stateReceiver?.let { try { appContext?.unregisterReceiver(it) } catch (_: Exception) {} }
        stateReceiver = null
        stateNetCallback?.let {
            try {
                val ctx = appContext
                val cm = ctx?.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                cm?.unregisterNetworkCallback(it)
            } catch (_: Exception) {}
        }
        handler.removeCallbacks(pendingNetLostRunnable)
        stateNetCallback = null
        // 停采清窗口：**不 flush**——不把"停用瞬间"的残值发出去
        unlockCount = 0
        unlockWindowStartMs = 0L
        screenOnAtMs = 0L
        log("state collection stopped (windows cleared, not flushed)")
    }

    // ── 应用使用采集（2.8.7 全量）──────────────────────────────────────
    // 形态：queryEvents 增量游标 + 跨调用保留的「进行中会话」；拉取只发生在
    // 既有唤醒点（心跳 tick / 熄屏 / Dart 回前台），**没有新定时器、没有 FGS**。
    // 脱敏在入队之前：命中 policy 的敏感包名 → 哨兵 masked.other。

    private var usageEnabled = false
    private var usageEmitted = 0
    private var usageCursorMs = 0L
    private var usageOpenPkg = ""
    private var usageOpenStart = 0L
    private var maskedPkgs: Set<String> = emptySet()
    private var foldShort = true
    private var usageFull = true     // usage_level == full/...（非 off）
    private var appStream = true     // app_level == stream（只有这档发「正在使用」）
    var policyHalted = false
        private set
    private var stateRequested = false
    private var lastNowPkg = ""
    private var lastNowEmitMs = 0L
    private var launcherPkg: String? = null
    private var usageStateLoaded = false
    private var drainAckInFlight = false
    private val screenOffSyncRunnable = Runnable {
        appContext?.let { ctx -> runCatching { syncUsageDays(ctx, days = 1) } }
    }

    private fun prefs(ctx: Context) =
        ctx.getSharedPreferences("peer_usage", Context.MODE_PRIVATE)

    private fun loadUsageState(ctx: Context) {
        val p = prefs(ctx)
        usageCursorMs = p.getLong("cursor", 0L)
        usageOpenPkg = p.getString("open_pkg", "") ?: ""
        usageOpenStart = p.getLong("open_start", 0L)
        lastNowPkg = p.getString("now_pkg", "") ?: ""
        lastNowEmitMs = p.getLong("now_ms", 0L)
        if (p.contains("policy_halted")) {
            policyHalted = p.getBoolean("policy_halted", false)
            usageFull = p.getBoolean("policy_usage_full", true)
            appStream = p.getBoolean("policy_app_stream", true)
            appOff = p.getBoolean("policy_app_off", false)
            foldShort = p.getBoolean("policy_fold_short", true)
            maskedPkgs = p.getStringSet("policy_masked_pkgs", emptySet())?.toSet() ?: emptySet()
        }
        usageStateLoaded = true
    }

    private fun saveUsageState(ctx: Context) {
        prefs(ctx).edit()
            .putLong("cursor", usageCursorMs)
            .putString("open_pkg", usageOpenPkg)
            .putLong("open_start", usageOpenStart)
            .putString("now_pkg", lastNowPkg)
            .putLong("now_ms", lastNowEmitMs)
            .apply()
    }

    private fun saveUsagePolicy(ctx: Context) {
        prefs(ctx).edit()
            .putBoolean("policy_halted", policyHalted)
            .putBoolean("policy_usage_full", usageFull)
            .putBoolean("policy_app_stream", appStream)
            .putBoolean("policy_app_off", appOff)
            .putBoolean("policy_fold_short", foldShort)
            .putStringSet("policy_masked_pkgs", maskedPkgs)
            .apply()
    }

    /** `PACKAGE_USAGE_STATS` 是否已授权（AppOps 口径，各 ROM 一致）。 */
    fun hasUsageAccess(ctx: Context): Boolean = try {
        val appOps = ctx.getSystemService(Context.APP_OPS_SERVICE) as AppOpsManager
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            appOps.unsafeCheckOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS,
                android.os.Process.myUid(), ctx.packageName)
        } else {
            @Suppress("DEPRECATION")
            appOps.checkOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS,
                android.os.Process.myUid(), ctx.packageName)
        }
        mode == AppOpsManager.MODE_ALLOWED
    } catch (e: Exception) {
        log("usage access check failed: ${e.message}")
        false
    }

    fun usageStatus(ctx: Context): Map<String, Any?> = mapOf(
        "granted" to hasUsageAccess(ctx),
        "enabled" to usageEnabled,
        "emitted" to usageEmitted,
        "cursor" to usageCursorMs)

    /**
     * 已安装应用清单（敏感清单多选用）：包名 + 名称，只取有启动器入口的应用，
     * 排除本 App 自己；上限 200 条（够用，且不把通道撑爆）。
     */
    fun installedApps(ctx: Context): Map<String, Any?> {
        val pm = ctx.packageManager
        val out = mutableListOf<Map<String, String>>()
        try {
            val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
            val list = pm.queryIntentActivities(intent, 0)
                .map { it.activityInfo.packageName }
                .distinct()
                .filter { it != ctx.packageName }
                .sorted()
            for (pkg in list.take(200)) {
                val label = try {
                    pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString()
                } catch (e: Exception) {
                    pkg
                }
                out.add(mapOf("pkg" to pkg, "label" to label))
            }
        } catch (e: Exception) {
            log("installedApps failed: ${e.message}")
        }
        return mapOf("apps" to out)
    }

    /** 跳系统「使用情况访问」页（授权只能用户自己在系统页点）。 */
    fun openUsageSettings(ctx: Context): Boolean = try {
        val intent = Intent(Settings.ACTION_USAGE_ACCESS_SETTINGS)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        ctx.startActivity(intent)
        true
    } catch (e: Exception) {
        log("open usage settings failed: ${e.message}")
        false
    }

    @Synchronized
    fun toggleUsage(ctx: Context, enable: Boolean): Map<String, Any?> {
        val c = ctx.applicationContext ?: ctx
        if (!enable) {
            usageEnabled = false
            log("usage collection stopped")
            return mapOf("ok" to true, "detail" to usageStatus(c))
        }
        if (policyHalted) {
            return mapOf("ok" to false, "reason" to "halted",
                "detail" to usageStatus(c))
        }
        if (!hasUsageAccess(c)) {
            // 未授权不报错、不弹窗：状态里如实说「未授权」，采集不启动
            return mapOf("ok" to false, "reason" to "no_permission",
                "detail" to usageStatus(c))
        }
        loadUsageState(c)
        usageEnabled = true
        log("usage collection started, cursor=$usageCursorMs")
        return mapOf("ok" to true, "detail" to usageStatus(c))
    }

    /** 手动拉一次（Dart 在 App 回前台/进页面时调用）。返回本次投递的会话数。 */
    fun pullUsage(ctx: Context): Map<String, Any?> {
        val c = ctx.applicationContext ?: ctx
        lastUsagePullMs = nowMs()
        if (!usageEnabled && !policyHalted && usageFull && !appOff && hasUsageAccess(c)) {
            loadUsageState(c)
            usageEnabled = true
        }
        val n = drainUsage(c)
        return mapOf("sessions" to n, "detail" to usageStatus(c))
    }

    /**
     * 分档策略下发：启停采集 + 脱敏清单 + 折叠开关 + 定位网格化。
     *
     * 停用（global_off / 暂停未到期）→ 停状态与使用采集（**不 flush**）。
     */
    @Synchronized
    fun applyPolicy(ctx: Context, policy: Map<String, Any?>): Map<String, Any?> {
        val c = ctx.applicationContext ?: ctx
        val globalOff = policy["global_off"] == true
        val until = (policy["paused_until"] as? Number)?.toDouble() ?: 0.0
        val pausedNow = until > System.currentTimeMillis() / 1000.0
        policyHalted = globalOff || pausedNow

        @Suppress("UNCHECKED_CAST")
        val pkgs = (policy["sensitive_pkgs"] as? List<*>) ?: emptyList<Any?>()
        maskedPkgs = pkgs.mapNotNull { it?.toString() }.filter { it.isNotEmpty() }.toSet()
        foldShort = policy["fold_short"] != false
        usageFull = (policy["usage_level"] ?: "full") != "off"
        appStream = (policy["app_level"] ?: "stream") == "stream"
        appOff = (policy["app_level"] ?: "stream") == "off"
        val locLevel = (policy["location_level"] ?: "exact").toString()
        val netLevel = (policy["network_level"] ?: "ssid").toString()
        gridStreet = locLevel == "street"
        lastPolicySummary =
            "halted=$policyHalted usage=${policy["usage_level"] ?: "full"} app=${policy["app_level"] ?: "stream"} loc=$locLevel net=$netLevel"
        saveUsagePolicy(c)

        if (policyHalted) {
            stopStateCollection()
            usageEnabled = false
        } else {
            if (stateRequested) startStateCollection(c)
            if (usageFull && !appOff && hasUsageAccess(c)) {
                loadUsageState(c)
                usageEnabled = true
            } else {
                usageEnabled = false
            }
        }
        log("policy applied: halted=$policyHalted masked=${maskedPkgs.size} " +
            "fold=$foldShort usage=$usageEnabled street=$gridStreet")
        return mapOf("ok" to true, "halted" to policyHalted,
            "usage" to usageEnabled, "street" to gridStreet)
    }

    /** 定位是否处于「仅街区」档（落点前圆整，服务端还会再兜一次）。 */
    var gridStreet = false
        private set

    /**
     * 拉一次增量使用事件并批量投递（onUsageBatch）。
     *
     * · 只投已闭合会话（`usage.session`）与「正在使用」（`usage.now`）；
     * · ACK 保护：仅当 Dart 返回 true 确认落盘后才推进 `usageCursorMs`/`usageOpenPkg`，
     *   避免队列写入前游标先行前进导致永久丢数。
     */
    private fun drainUsage(ctx: Context): Int {
        val c = ctx.applicationContext ?: ctx
        if (!usageStateLoaded) loadUsageState(c)
        if (!usageEnabled || policyHalted || !usageFull || appOff || drainAckInFlight) return 0
        val now = System.currentTimeMillis()
        val from = if (usageCursorMs > 0) usageCursorMs else now - 6 * 3600_000L
        val usm = c.getSystemService(Context.USAGE_STATS_SERVICE) as? UsageStatsManager
            ?: return 0
        val events = try {
            usm.queryEvents(from, now)
        } catch (e: Exception) {
            log("queryEvents failed: ${e.message}")
            null
        } ?: return 0

        val raw = ArrayList<UsageGates.Raw>()
        val ev = UsageEvents.Event()
        while (events.hasNextEvent()) {
            if (!events.getNextEvent(ev)) break
            val kind = ev.eventType
            if (kind != UsageGates.EVENT_RESUMED && kind != UsageGates.EVENT_PAUSED) continue
            val pkg = ev.packageName ?: continue
            if (isExcluded(c, pkg)) continue
            raw.add(UsageGates.Raw(pkg, ev.timeStamp, kind == UsageGates.EVENT_RESUMED))
        }
        raw.sortBy { it.ts }
        lastUsageRawCount = raw.size

        val open = UsageGates.sanitizeOpen(
            if (usageOpenPkg.isNotEmpty() && usageOpenStart > 0)
                UsageGates.Open(usageOpenPkg, usageOpenStart) else null, now)
        val paired = UsageGates.pairIncremental(open, raw)

        val batch = ArrayList<Map<String, Any?>>()
        for (s in paired.sessions) {
            val sec = s.durSec
            if (sec <= 0) continue
            if (UsageGates.shouldDrop(sec, foldShort)) continue // 端侧折叠：不入队
            val (pkg, masked) = UsageGates.mask(s.pkg, maskedPkgs)
            batch.add(mapOf(
                "kind" to "usage.session",
                "payload" to mapOf(
                    "pkg" to pkg,
                    "app" to if (masked) UsageGates.MASK_APP else labelOf(c, s.pkg),
                    "masked" to masked,
                    "start" to s.start / 1000.0,
                    "end" to s.end / 1000.0,
                    "dur" to sec,
                ),
            ))
        }

        var nextNowPkg = lastNowPkg
        var nextNowEmitMs = lastNowEmitMs
        val running = paired.open
        if (running != null && appStream) {
            val (pkg, masked) = UsageGates.mask(running.pkg, maskedPkgs)
            if (UsageGates.shouldEmitNow(lastNowPkg, lastNowEmitMs, pkg, now)) {
                batch.add(mapOf(
                    "kind" to "usage.now",
                    "payload" to mapOf(
                        "pkg" to pkg,
                        "app" to if (masked) UsageGates.MASK_APP else labelOf(c, running.pkg),
                        "masked" to masked,
                        "since" to running.start / 1000.0,
                    ),
                ))
                nextNowPkg = pkg
                nextNowEmitMs = now
            }
        }

        val nextOpenPkg = paired.open?.pkg ?: ""
        val nextOpenStart = paired.open?.start ?: 0L
        val nextCursorMs = UsageGates.advanceCursor(usageCursorMs, paired.maxTs, now)

        if (batch.isEmpty()) {
            usageOpenPkg = nextOpenPkg
            usageOpenStart = nextOpenStart
            usageCursorMs = nextCursorMs
            saveUsageState(c)
            return 0
        }

        val messenger = stateMessenger ?: return 0
        drainAckInFlight = true
        val invoke = Runnable {
            try {
                MethodChannel(messenger, channelName).invokeMethod(
                    "onUsageBatch",
                    mapOf("items" to batch),
                    object : MethodChannel.Result {
                        override fun success(res: Any?) {
                            drainAckInFlight = false
                            if (res == true) {
                                usageOpenPkg = nextOpenPkg
                                usageOpenStart = nextOpenStart
                                usageCursorMs = nextCursorMs
                                lastNowPkg = nextNowPkg
                                lastNowEmitMs = nextNowEmitMs
                                usageEmitted += batch.size
                                lastUsageEmitMs = nowMs()
                                saveUsageState(c)
                                log("usage batch acked: ${batch.size}, cursor=$usageCursorMs")
                            }
                        }

                        override fun error(code: String, message: String?, details: Any?) {
                            drainAckInFlight = false
                            log("usage batch error: $code $message")
                        }

                        override fun notImplemented() {
                            drainAckInFlight = false
                        }
                    },
                )
            } catch (e: Exception) {
                drainAckInFlight = false
                log("emitUsageBatch failed: ${e.message}")
            }
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            invoke.run()
        } else {
            handler.post(invoke)
        }
        return batch.size
    }

    /**
     * C1 按日回溯快照同步（7 天回补窗口，按空间时区切日）。
     * · 双守卫：`isUserUnlocked` 与 `hasUsageAccess`（及 policy 未停用）；
     * · 不满足守卫或当日事件为空时静默跳过，绝不发空快照覆写服务端历史；
     * · 带 `-6h` 预读交 `UsageGates.reconstructDay` 重构，经 `onUsageDaySnapshot` 投递 Dart。
     */
    fun syncUsageDays(
        ctx: Context,
        days: Int = 7,
        tzId: String = "Asia/Shanghai",
    ): Map<String, Any?> {
        val c = ctx.applicationContext ?: ctx
        if (!usageStateLoaded) loadUsageState(c)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val um = c.getSystemService(Context.USER_SERVICE) as? UserManager
            if (um != null && !um.isUserUnlocked) {
                return mapOf("ok" to false, "reason" to "locked", "days" to 0)
            }
        }
        if (policyHalted || !usageFull || appOff || !hasUsageAccess(c)) {
            return mapOf("ok" to false, "reason" to "unavailable", "days" to 0)
        }
        val usm = c.getSystemService(Context.USAGE_STATS_SERVICE) as? UsageStatsManager
            ?: return mapOf("ok" to false, "reason" to "no_usm", "days" to 0)

        val tz = TimeZone.getTimeZone(tzId)
        val dayFmt = SimpleDateFormat("yyyy-MM-dd", Locale.US).apply { timeZone = tz }
        val cal = Calendar.getInstance(tz).apply {
            set(Calendar.HOUR_OF_DAY, 0)
            set(Calendar.MINUTE, 0)
            set(Calendar.SECOND, 0)
            set(Calendar.MILLISECOND, 0)
        }
        val now = System.currentTimeMillis()
        val count = days.coerceIn(1, 14)
        val excluded = excludedPkgSet(c)
        var synced = 0

        for (offset in (count - 1) downTo 0) {
            val dayCal = (cal.clone() as Calendar).apply { add(Calendar.DAY_OF_YEAR, -offset) }
            val dayStartMs = dayCal.timeInMillis
            val nextCal = (dayCal.clone() as Calendar).apply { add(Calendar.DAY_OF_YEAR, 1) }
            val dayEndMs = nextCal.timeInMillis
            val queryTo = minOf(dayEndMs, now)
            if (queryTo <= dayStartMs) continue

            val queryFrom = dayStartMs - 6 * 3600_000L
            val events = try {
                usm.queryEvents(queryFrom, queryTo)
            } catch (e: Exception) {
                log("syncUsageDays queryEvents failed: ${e.message}")
                null
            } ?: continue

            val collected = ArrayList<UsageGates.SystemEvent>()
            val ev = UsageEvents.Event()
            var hasInDay = false
            while (events.hasNextEvent()) {
                if (!events.getNextEvent(ev)) break
                val t = ev.eventType
                if (t == UsageGates.EVENT_RESUMED ||
                    t == UsageGates.EVENT_PAUSED ||
                    t == UsageGates.EVENT_STOPPED ||
                    t == UsageGates.EVENT_SCREEN_INTERACTIVE ||
                    t == UsageGates.EVENT_SCREEN_NON_INTERACTIVE ||
                    t == UsageGates.EVENT_KEYGUARD_HIDDEN
                ) {
                    val pkg = ev.packageName ?: ""
                    collected.add(UsageGates.SystemEvent(t, pkg, ev.timeStamp))
                    if (ev.timeStamp >= dayStartMs) hasInDay = true
                }
            }
            if (!hasInDay) continue

            val dayStr = dayFmt.format(dayCal.time)
            val snap = UsageGates.reconstructDay(
                day = dayStr,
                dayStartMs = dayStartMs,
                dayEndMs = dayEndMs,
                nowMs = now,
                events = collected,
                excludedPkgs = excluded,
                sensitivePkgs = maskedPkgs,
                foldShort = foldShort,
                labelResolver = { p -> labelOf(c, p) },
            )
            if (snap.screenSec <= 0 && snap.unlocks <= 0 && snap.sessions.isEmpty()) {
                continue // 绝不发空快照
            }
            emitUsageDaySnapshot(snap)
            synced += 1
        }
        return mapOf("ok" to true, "days" to synced)
    }

    private fun excludedPkgSet(ctx: Context): Set<String> {
        val home = launcherPkg ?: try {
            val intent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
            val ri = ctx.packageManager.resolveActivity(intent, PackageManager.MATCH_DEFAULT_ONLY)
            ri?.activityInfo?.packageName
        } catch (_: Exception) {
            null
        }?.also { launcherPkg = it }
        return buildSet {
            add(ctx.packageName)
            add("com.android.systemui")
            if (!home.isNullOrEmpty()) add(home)
        }
    }

    private fun emitUsageDaySnapshot(snap: UsageGates.DaySnapshot) {
        val messenger = stateMessenger ?: return
        val payload = mapOf(
            "day" to snap.day,
            "snapshot_end" to snap.snapshotEndSec,
            "screen_sec" to snap.screenSec,
            "unlocks" to snap.unlocks,
            "folded_count" to snap.foldedCount,
            "screen_windows" to snap.screenWindows.map { listOf(it.startSec, it.endSec) },
            "apps" to snap.apps.map {
                mapOf("pkg" to it.pkg, "app" to it.app, "sec" to it.sec, "masked" to it.masked)
            },
            "sessions" to snap.sessions.map {
                mapOf(
                    "pkg" to it.pkg,
                    "app" to it.app,
                    "start" to it.startSec,
                    "end" to it.endSec,
                    "dur" to it.durSec,
                    "masked" to it.masked,
                )
            },
        )
        val invoke = Runnable {
            try {
                MethodChannel(messenger, channelName).invokeMethod("onUsageDaySnapshot", payload)
            } catch (e: Exception) {
                log("emitUsageDaySnapshot failed: ${e.message}")
            }
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            invoke.run()
        } else {
            handler.post(invoke)
        }
    }

    /** 自身 / 桌面 launcher / SystemUI 不记（照令文 §2.2 排除项）。 */
    private fun isExcluded(ctx: Context, pkg: String): Boolean = pkg in excludedPkgSet(ctx)

    /** 应用名（解析不到就用包名，不编名字）。 */
    private fun labelOf(ctx: Context, pkg: String): String = try {
        val pm = ctx.packageManager
        val info = pm.getApplicationInfo(pkg, 0)
        pm.getApplicationLabel(info).toString()
    } catch (e: Exception) {
        pkg
    }

    /** 电量：Δ≥2%（与**上次已报值**比）或充电翻转才报，60s 防抖。 */
    private fun onBattery(intent: Intent) {
        val level = intent.getIntExtra(android.os.BatteryManager.EXTRA_LEVEL, -1)
        val status = intent.getIntExtra(android.os.BatteryManager.EXTRA_STATUS, -1)
        val charging = status == android.os.BatteryManager.BATTERY_STATUS_CHARGING ||
            status == android.os.BatteryManager.BATTERY_STATUS_FULL
        if (level < 0 || level > 100) return

        val now = nowMs()
        val chargingFlag = if (charging) 1 else 0
        val decision = StateGates.battery(
            level = level, chargingFlag = chargingFlag,
            emittedLevel = batEmittedLevel, seenCharging = batSeenCharging,
            lastEmitMs = batLastEmitMs, nowMs = now)
        batSeenCharging = chargingFlag // 看到即算（翻转判定基线）
        if (!decision) return
        batLastEmitMs = now
        batEmittedLevel = level
        emitState("state.battery", mapOf("level" to level, "charging" to charging))
    }

    private fun onNetwork(caps: NetworkCapabilities) {
        val type = when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> "cell"
            else -> "none"
        }
        val ssid = if (type == "wifi") readWifi() else ""
        onNetworkType(type, ssid)
    }

    /** 网络：类型变化即报（30s 防抖），SSID 抖动 5min 冷却。 */
    private fun onNetworkType(type: String, ssid: String) {
        val now = nowMs()
        val decision = StateGates.net(
            type = type, ssid = ssid,
            lastType = netLastType, lastSsid = netLastSsid,
            lastEmitMs = netLastEmitMs, ssidLastEmitMs = ssidLastEmitMs, nowMs = now)
        // 🔴 基线只在**确实上报**后才前进：被防抖压住就保留旧基线，
        // 否则「onLost 立刻吃满 30s 窗口 → 新网回调被压 → 基线却已改成新类型」
        // 会永久丢失这次切换（2.8.7 傍晚批 1-2 采集侧缺陷 3）。
        if (!decision) return
        netLastType = type
        netLastSsid = ssid
        netLastEmitMs = now
        if (type == "wifi") ssidLastEmitMs = now
        emitState("state.net", mapOf("net" to type, "ssid" to ssid))
    }

    private fun onUnlock() {
        if (unlockCount == 0) unlockWindowStartMs = nowMs()
        unlockCount += 1
        drainUnlockIfDue()
    }

    private fun onScreenOff() {
        val started = screenOnAtMs
        screenOnAtMs = 0L
        if (started > 0L) {
            val sec = StateGates.screenSessionSec(started, nowMs())
            if (sec > 0) emitState("state.screen", mapOf("session_sec" to sec, "on" to false))
        }
        drainUnlockIfDue()
        // 使用会话的唤醒点之一（令文 §2.2：骑既有唤醒点，不新增定时器）
        appContext?.let { drainUsage(it) }
        handler.removeCallbacks(screenOffSyncRunnable)
        handler.postDelayed(screenOffSyncRunnable, 1500L)
    }

    /** 10 分钟窗口聚合：借解锁/熄屏事件自然触发，不新增定时器。 */
    private fun drainUnlockIfDue() {
        if (unlockCount == 0 || unlockWindowStartMs == 0L) return
        val now = nowMs()
        if (!StateGates.unlockDue(unlockCount, unlockWindowStartMs, now)) return
        emitState("state.unlock", mapOf(
            "count" to unlockCount,
            "window_sec" to ((now - unlockWindowStartMs) / 1000).toInt()))
        unlockCount = 0
        unlockWindowStartMs = 0L
    }


    fun refreshNetwork() {
        if (stateEnabled) {
            val curNet = readNet()
            if (curNet in setOf("wifi", "cell", "none")) {
                onNetworkType(curNet, if (curNet == "wifi") readWifi() else "")
            }
        }
    }

    fun onHeartbeat() {
        refreshNetwork()
        // 使用会话的唤醒点之二：心跳 tick（既有静止心跳，不新增定时器）
        appContext?.let { runCatching { drainUsage(it) } }
    }
}
