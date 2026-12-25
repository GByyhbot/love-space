package cn.iepose.lovespace.love_space

import android.Manifest
import android.app.Activity
import android.app.AlarmManager
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.OutputStreamWriter
import java.lang.ref.WeakReference
import java.net.HttpURLConnection
import java.net.URL
import java.util.Locale

/**
 * 2.8.0 定位守护第 0 步 · 路线 B：原生 LocationManager 三 provider 采集 +
 * 端上 GCJ-02 转换 + 原生自足批量上报（全链路在 FGS 进程内，不依赖任何
 * Flutter isolate——flutter_foreground_task 的服务 isolate 是独立 engine，
 * 主 engine 的 channel 服务侧收不到，故采集/上报全在原生层，Dart 只发
 * start(token, baseUrl) / stop 指令）。
 *
 * 🔴 红线依据：国产小米机无 GMS，FusedLocationProvider 回调永不触发
 * （开源实证）。🔴 couple-tracker 无 LICENSE：只借鉴设计与参数，本文件自研。
 *
 * 采样口径（提示词主体二，参数集中此处便于二期调参）：
 * · 位移触发 25 m（GPS/NETWORK，硬件级系统判断）；minTime 15 s；
 * · PASSIVE 零耗电补点（复用其他 App 的定位结果）；
 * · 静止判定：连续 3 次位移 <25 m → 降 5 min 心跳（附带状态字段）；
 *   恢复有效位移即回行进节奏；
 * · 精度过滤：acc>100 m 丢弃；50<acc≤100 m 只更新 latest 不入轨迹；
 * · 批量上报：攒满 5 条或距上次成功超 3 min；队列上限 50 条溢出丢最旧；
 *   失败保留队列网络恢复补传（置 backfilled 标记）；
 * · 坐标：端上 WGS-84→GCJ-02 转换后上报（后端入库统一 GCJ-02，不二次转换）。
 *
 * ── 2.8.0 fix7：静止心跳改真定时器（24h 复盘实证的断档根因）───────────
 * 旧实现把「静止 5 min 心跳」写成 onLocation() 内部的**门控**：静止时
 * GPS/NETWORK 不产回调、PASSIVE 依赖别的 App，回调不来 → 心跳永不触发，
 * 整夜 0 轨迹点（复盘 5 段 >60min 断档，backfill 全 0＝压根没产点）。
 * 现在：
 * 1. **AlarmManager 真定时器**（`ELAPSED_REALTIME_WAKEUP` +
 *    `setAndAllowWhileIdle`）。不用 `Handler.postDelayed`：Doze 下会停表。
 *    注：本 App 的 FGS 是 `specialUse`（flutter_foreground_task，
 *    `allowWakeLock: true` 持部分唤醒锁），理论上持有唤醒锁时 Handler 也能
 *    跑，但那是插件配置的副作用、改一行配置就静默失效，不能当契约；
 *    且 Doze 下闹钟本身也是被推迟的对象，`setAndAllowWhileIdle` 是最小
 *    可行集（深度 idle 会被节流到约 9–15 min 一次，仍满足验收口径）。
 * 2. **时钟统一 `SystemClock.elapsedRealtime()`**：`lastSentAt` /
 *    `lastFlushAt` 全改 elapsed 口径，不再与墙钟混用（墙钟可被用户改，
 *    且跨时区/校时会出现负间隔）。上报载荷里的 `ts` 仍是墙钟（服务端要
 *    epoch），两码事。
 * 3. **去重豁免**：心跳点（定时器路径 + 回调路径 heartbeat=true）跳过
 *    <10 m 的 lastEnqueued 去重——静止点与上一点必然 <10 m，旧实现即使
 *    偶有回调触发心跳也会被去重丢弃（`heartbeat` 变量当时置后无人消费）。
 * 4. **acc 口径防坑**：心跳点只沿用**最后一次 acc ≤ 50 的入点定位**
 *    （[lastAccepted]），不拿 lastSent/latest 快照冒充（快照可能来自
 *    50–100 的精度层，拿它造点等于给轨迹注水）。无 acc ≤ 50 历史点时
 *    退化为只保鲜 latest。冷启动即静止且无任何历史点 → 跳过不造假点。
 * 5. **latest 保鲜**：tick 即使不产轨迹点也刷新 lastSent 并 flush，
 *    使对方端「最后在线」不冻结。
 * 6. **防双发**：两条路径共用 [lastSentAt] 门控，同一 5 min 窗口只出一点
 *    （先到者为准），tick 被门控时只续挂下一次闹钟、不补点。
 *
 * ── 2.8.0 fix8：flush 单飞 + accepted 计数 + 无回调兜底心跳 ────────────
 * fix7 回执附带的诊断实证了两处原生缺陷，本批收口：
 * 1. **flush 单飞锁**：原实现每次入队 ≥5 条就 spawn 一个上报线程，请求在途
 *    期间队列未消费，下一次入队再 spawn → 多个线程取到**同一批**，各自 2xx
 *    后都按本地批次长度累加 `reportedCount`，同一批被重复计数（卡面「已报」
 *    虚高、服务端按 id 幂等挡掉所以落点数不涨）。现在 `flushing` 单飞 +
 *    `flushPending` 尾随标志，在途请求只允许一个。
 * 2. **队列线程安全**：`queue`（ArrayDeque）原来被主线程写、上报线程读，
 *    无锁。现在上报前在 **main** 线程切片成不可变快照（id 列表 + payload
 *    字符串），后台线程只持快照；2xx 回 main 线程按快照 id 从队头移除。
 * 3. **reportedCount 按服务端 `accepted` 累加**：后端
 *    `POST /api/peer/location` 返回 `{'ok': True, 'accepted': <int>}`
 *    （`app/main.py:1852`，`accepted` 只统计真正落库条数，幂等 dup/非法行
 *    不计）。解析失败/旧服务端缺字段一律按 0，不抛异常；空 points 只保鲜
 *    latest 的响应恒为 0，不再虚增。
 * 4. **无回调兜底心跳**：fix7 只在 `stillMode` 置位时挂表，覆盖不到「刚移动
 *    完就熄屏、静止回调不足 3 次」的整夜空窗。现在只要**采集中且已有历史
 *    定位**就一直维持一根 5 min 闹钟，锚点恒为 `lastSentAt + HEARTBEAT_MS`
 *    （不以 tick 时刻漂移累加）；tick 时距上次上报不足一个窗口说明期间正常
 *    运动出了回调 → 不补点，只按新锚点续挂。
 *
 * [peer-loc] 前缀调试日志（采样切换/上报成败/补传量），本段保留不删。
 */
object PeerLocNative {
    /** 看门狗/恢复口使用的单例引用。 */
    val instance: PeerLocNative get() = this
    private const val CHANNEL = "peer_loc/native"
    const val TAG = "peer-loc"

    // ── 参数集中（二期调参）────────────────────────────────────────────
    private const val MIN_DISTANCE_M = 25f
    private const val MIN_TIME_MS = 15_000L
    // fix8：静止判定门槛仍在 HeartbeatGate（shouldEnterStill 的默认参数），
    // 这里不再复制一份常量，避免两处口径漂移
    private const val STILL_HEARTBEAT_MS = HeartbeatGate.HEARTBEAT_MS
    private const val ACC_DROP_M = 100.0        // >100 m 丢弃
    private const val ACC_LATEST_ONLY_M = 50.0  // >50 m 只更新 latest
    private const val BATCH_MAX = 5
    private const val BATCH_FLUSH_MS = 3 * 60_000L
    private const val QUEUE_MAX = 50
    private const val POINT_RETENTION_HINT = 15 // 仅注释口径，清理在后端

    /** 静止心跳 tick 的私有广播 action（仅进程内动态注册，RECEIVER_NOT_EXPORTED）。 */
    private const val HEARTBEAT_ACTION = "cn.iepose.lovespace.love_space.PEER_HEARTBEAT"
    private const val HEARTBEAT_REQUEST_CODE = 0x4842 // 'HB'，固定即可（单闹钟）

    private var lm: LocationManager? = null
    private val listeners = mutableListOf<LocationListener>()

    // ── 2.8.10 换源（规格 2026-11-30 §3）：源开关持久化 ────────────────
    // 偏好文件 `peer_loc`，键 `source`：`amap`（默认，本段交付即默认高德）/ `native`。
    private const val PREF_LOC = "peer_loc"
    private const val KEY_SOURCE = "source"
    const val SOURCE_AMAP = "amap"
    const val SOURCE_NATIVE = "native"

    /**
     * 运行判定「唯一口径」（修复令第 1 项）：
     * 源=amap 看高德客户端是否起来；源=native 看原生监听列表。
     *
     * 🔴 历史坑：换源首轮判定仍用「listeners 非空」→ amap 路径从不加 listeners，
     * 于是 toggle 恒判失败、status 恒「未运行」、心跳永不武装（31 条 fatal 实证）。
     */
    fun isCollectorRunning(source: String, amapRunning: Boolean, nativeListeners: Int): Boolean =
        CollectorRunningGate.isRunning(source, amapRunning, nativeListeners)

    private fun collectorRunning(): Boolean {
        val ctx = appContext ?: return false
        return isCollectorRunning(readLocationSource(ctx), AmapLocSource.isRunning(), listeners.size)
    }

    /** 供看门狗（纯原生入口）只读采集态；不依赖 Dart。 */
    fun collectorRunningPublic(ctx: Context): Boolean {
        val c = appContext ?: ctx.applicationContext
        return isCollectorRunning(readLocationSource(c), AmapLocSource.isRunning(), listeners.size)
    }

    /**
     * L1 被杀自恢复 · 无 Activity 入口（机制 A 主路径，Muse 2026-12-01）。
     *
     * 从原生侧安全副本读 expected_on / cookie / baseUrl；expected_on=true 且
     * 采集没在跑时，回填凭据并调现行 `start()`（按源路径，含 CollectorRunningGate
     * 与零新解看门狗），**不另写一套启动逻辑**。
     *
     * 失败隔离：任何一步失败只落 log 一行，不抛异常——恢复失败不许拖垮
     * 调用方（NotifyTaskHandler.onStart 的消息链 / WorkManager worker）。
     */
    @Synchronized
    fun ensureResumedFromPersisted(ctx: Context): Boolean {
        return try {
            if (collectorRunning()) {
                LocationRecoveryDiagnostics.recordResumeBranch("already_running")
                return true
            }
            val saved = L1SecureStore.readSession(ctx)
            if (saved == null) {
                LocationRecoveryDiagnostics.recordResumeBranch("expected_off")
                log("resume: expected_on=false, skip")
                return false
            }
            val cookie = saved.cookie
            val base = saved.base
            if (cookie.isNullOrBlank() || base.isNullOrBlank()) {
                LocationRecoveryDiagnostics.recordResumeBranch("missing_persisted_session")
                log("resume: missing cookie/base in secure store, skip")
                return false
            }
            sessionCookie = cookie
            baseUrl = base
            log("resume: restoring from persisted (source=${readLocationSource(ctx)})")
            start(ctx)
            val running = collectorRunning()
            LocationRecoveryDiagnostics.recordResumeBranch(if (running) "collector_running" else "start_not_running")
            running
        } catch (t: Throwable) {
            LocationRecoveryDiagnostics.recordResumeBranch("exception:${t.javaClass.simpleName}")
            log("resume failed: ${t.javaClass.simpleName} ${t.message}")
            false
        }
    }

    internal fun resumeFromMessageService(ctx: Context): Boolean {
        val fine = fineGranted(ctx)
        val background = backgroundGranted(ctx)
        LocationRecoveryDiagnostics.recordFgsChecks(fine, background)
        if (!fine || !background) {
            LocationRecoveryDiagnostics.recordFgsOutcome(if (!fine) "fine_denied" else "background_denied")
            return false
        }
        val resumed = ensureResumedFromPersisted(ctx)
        LocationRecoveryDiagnostics.recordFgsOutcome(if (resumed) "resumed" else "resume_failed")
        return resumed
    }

    /** 3.8.5：WorkManager 看门狗恢复口与机制 A 同口径，缺后台始终定位权限时不强启。 */
    internal fun resumeFromWatchdog(ctx: Context): Boolean {
        val fine = fineGranted(ctx)
        val background = backgroundGranted(ctx)
        if (!fine || !background) {
            LocationRecoveryDiagnostics.recordResumeBranch(if (!fine) "fine_denied" else "background_denied")
            return false
        }
        return ensureResumedFromPersisted(ctx)
    }

    fun readLocationSource(ctx: Context): String =
        ctx.getSharedPreferences(PREF_LOC, Context.MODE_PRIVATE)
            .getString(KEY_SOURCE, SOURCE_AMAP) ?: SOURCE_AMAP

    fun writeLocationSource(ctx: Context, source: String): Boolean {
        if (source != SOURCE_AMAP && source != SOURCE_NATIVE) return false
        ctx.getSharedPreferences(PREF_LOC, Context.MODE_PRIVATE).edit()
            .putString(KEY_SOURCE, source).apply()
        return true
    }

    private val handler = Handler(Looper.getMainLooper())

    /** 状态事件回传 Dart 用的 messenger（register 时存，emit 时建通道）。 */
    private var stateMessenger: io.flutter.plugin.common.BinaryMessenger? = null

    // 会话凭据（Dart 端 start 注入；进程内保存，服务被杀随进程消失）
    private var sessionCookie: String? = null
    private var baseUrl: String? = null
    private var appContext: Context? = null

    // 采集态
    private val debouncer = LocationDebouncer()
    private var adaptiveStationaryActive = false
    private var nextFlushAllowedAtElapsed = 0L
    private val queue = ArrayDeque<JSONObject>()
    private var lastSent: JSONObject? = null
    private var lastEnqueued: JSONObject? = null

    /** 最后一次 **acc ≤ 50 且已入轨迹点** 的定位（GCJ 坐标 + acc），心跳点唯一来源。 */
    private var lastAccepted: JSONObject? = null
    private var lastSentAt = 0L      // elapsedRealtime 口径（fix7 统一时钟）
    private var stillCount = 0
    private var stillMode = false
    private var lastFlushAt = 0L     // elapsedRealtime 口径
    private var reportedCount = 0
    private var droppedCount = 0
    private var lastError: String? = null
    private var receivedCount = 0
    @Volatile private var lastReceivedAt = 0L
    @Volatile private var lastFlushWallMs = 0L

    // Diagnostics & activity reference
    private var activityRef: WeakReference<Activity>? = null
    private var pendingPermResult: MethodChannel.Result? = null
    private var pendingPermCode: Int = 0

    private val places = PeerPlaceLookup { log(it) }
    private val reports = PeerDeviceReports(
        handler, CHANNEL, { appContext }, { stateMessenger },
        ::readNet, ::readWifi, ::fatal, { log(it) },
    )
    private val sourceCheck = LocationSourceCheck(
        lock = this,
        post = { task, delay -> handler.postDelayed(task, delay) },
        remove = { task -> handler.removeCallbacks(task) },
    )

    // fix7 心跳定时器态
    private var heartbeatReceiver: BroadcastReceiver? = null
    private var heartbeatArmed = false
    private var heartbeatTicks = 0   // 诊断：tick 实际触发次数（真机复验看此值）
    private var armedTarget = 0L     // 已挂闹钟的目标时刻（elapsed），避免重复 set

    // fix8 上报单飞态（全部只在 main 线程读写）
    private var flushGeneration = 0L
    private var flushing = false
    private var flushPending = false

    private fun log(msg: String) = android.util.Log.d(TAG, msg)

    fun register(messenger: io.flutter.plugin.common.BinaryMessenger, context: Context) {
        LocationWatchdog.cancelPointSchedule(context)
        appContext = context.applicationContext
        stateMessenger = messenger
        if (context is Activity) {
            activityRef = WeakReference(context)
        }
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                // ── 2.8.0 fix4 胶水重做：单一原生入口（一口价）──────────
                // Dart 只搬运 {enable, cookie, baseUrl}（凭据从 secure_storage
                // 正本读出后下传，Dart 只做渲染），一切权限判定/启停/状态
                // 都在本原生层收口，返回 {ok, reason, detail}。
                "toggle" -> {
                    val args = call.arguments() as? Map<*, *>
                    val enable = args?.get("enable") == true
                    val r = synchronized(PeerLocNative) {
                        sessionCookie = args?.get("cookie") as? String
                        baseUrl = args?.get("baseUrl") as? String
                        toggle(context, enable)
                    }
                    result.success(r)
                }
                // ── 2.8.7 自动报备：设备状态采集开关（独立于定位）────────
                // 为什么不挂在 toggle 里：验收要求「只开 events、关 location
                // 也要状态新鲜」，而 toggle 受定位权限硬门槛约束。状态采样
                // 只需要动态广播 + NetworkCallback（SSID 缺定位权限时降级
                // type-only），因此单开一个入口，不动定位的既有判定。
                "toggleState" -> {
                    val args = call.arguments() as? Map<*, *>
                    result.success(toggleState(context, args?.get("enable") == true))
                }
                "stateStatus" -> result.success(stateStatus())
                // L1 自恢复：FGS 复活 / WorkManager 看门狗调用的无 Activity 恢复口
                "ensureResumed" -> result.success(ensureResumedFromPersisted(context))
                // 登出 / 401 彻底重置：停定位/状态/使用采集 + 清空内存与 L1SecureStore 凭据 + 取消看门狗
                "logoutReset" -> {
                    runCatching { toggle(context, false) }
                    runCatching { toggleState(context, false) }
                    runCatching { toggleUsage(context, false) }
                    sessionCookie = null
                    baseUrl = null
                    L1SecureStore.clearAll(context)
                    LocationWatchdog.cancelWatchdog(context)
                    result.success(mapOf("ok" to true))
                }
                // ── 2.8.7 全量：应用使用采集（UsageStats）＋ 分档策略执行 ──
                // 采集同样不新建服务：queryEvents 骑既有唤醒点（心跳 tick /
                // 熄屏 / Dart 回前台拉一次），只把会话投给 Dart 入队。
                "toggleUsage" -> {
                    val args = call.arguments() as? Map<*, *>
                    result.success(toggleUsage(context, args?.get("enable") == true))
                }
                "usageStatus" -> result.success(usageStatus(context))
                "openUsageSettings" -> result.success(openUsageSettings(context))
                "pullUsage" -> result.success(pullUsage(context))
                "syncUsageDays" -> {
                    val args = call.arguments() as? Map<*, *>
                    val days = (args?.get("days") as? Number)?.toInt() ?: 7
                    val tzId = (args?.get("tzId") as? String)?.takeIf { it.isNotBlank() }
                        ?: "Asia/Shanghai"
                    result.success(syncUsageDays(context, days, tzId))
                }
                "installedApps" -> result.success(installedApps(context))
                "applyPolicy" -> {
                    val args = call.arguments() as? Map<*, *>
                    @Suppress("UNCHECKED_CAST")
                    val policy = (args?.get("policy") as? Map<*, *>)
                        ?.entries?.associate { it.key.toString() to it.value }
                    result.success(applyPolicy(context, policy ?: emptyMap()))
                }
                "status" -> result.success(status())
                "exportFatal" -> result.success(exportFatalLog())
                // ── 2.8.0 fix6 B3：电池优化豁免（设置卡入口）──────────
                // 状态查询走平台 API（PowerManager），不做任何推断；
                // 申请走系统对话框（ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS），
                // 是否真的豁免由系统决定，本层只回传「意图是否送出」。
                "batteryIgnored" -> result.success(batteryIgnored(context))
                "requestIgnoreBattery" -> result.success(requestIgnoreBattery(context))
                "permissions" -> result.success(permissions(context))
                "openAppSettings" -> result.success(openAppSettings(context))
                "openNotificationSettings" -> result.success(openNotificationSettings(context))
                "openAutoStartSettings" -> result.success(openAutoStartSettings(context))
                "requestLocationPermission" -> {
                    val args = call.arguments() as? Map<*, *>
                    requestLocationPermissionAsync(context, args?.get("background") == true, result)
                }
                "requestNotificationPermission" -> requestNotificationPermissionAsync(context, result)
                "diagnostics" -> result.success(diagnostics(context))
                else -> result.notImplemented()
            }
        }
    }

    /**
     * 2.8.0 fix4：FINE 硬门槛判定（toggle 内部分别回报 fine/background 两值，
     * 缺后台走对应引导；background 是否真生效再由回调探针实证）。
     */
    fun hasPermission(context: Context): Boolean = fineGranted(context)

    /** FINE 定位：checkSelfPermission 硬门槛（各 ROM 口径一致）。 */
    fun fineGranted(context: Context): Boolean =
        ContextCompat.checkSelfPermission(context, Manifest.permission.ACCESS_FINE_LOCATION) ==
            PackageManager.PERMISSION_GRANTED

    /**
     * BACKGROUND 定位（Android 11+ / MIUI 兼容口径）：
     * 权限 API（checkSelfPermission/geolocator 枚举）在部分 ROM 上
     * 「已授仍报 denied」不可作事实源（真机实证）——background 是否真生效
     * 以**回调实证探针**为准：start 后统计真实 location 回调数（received），
     * Dart 侧轮询 stats，3 min 内 0 回调即判定后台定位未生效并给用户可见
     * 说明（权限 API 只做 FINE 硬门槛与引导）。
     */
    fun backgroundGranted(context: Context): Boolean =
        ContextCompat.checkSelfPermission(
            context, Manifest.permission.ACCESS_BACKGROUND_LOCATION) ==
            PackageManager.PERMISSION_GRANTED

    /** 启用前置检查：逐项给出缺失原因（FINE 硬门槛；background 走探针实证）。 */
    fun startReason(context: Context): String? = when {
        !fineGranted(context) -> "需要定位权限（使用期间/始终允许）"
        else -> null
    }

    /** 权限两值 detail（fix4 分开回报口径）。 */
    private fun detailMap(context: Context): Map<String, String> = mapOf(
        "fine" to (if (fineGranted(context)) "granted" else "denied"),
        "background" to (if (backgroundGranted(context)) "granted" else "denied"))

    /** 胶水一口价：开/关。返回 {ok, reason, detail}（Dart 只渲染）。 */
    @Synchronized
    fun toggle(context: Context, enable: Boolean): Map<String, Any?> {
        if (!enable) {
            stop()
            L1SecureStore.clearAll(context)
            return mapOf("ok" to true, "reason" to "", "detail" to detailMap(context))
        }
        // 权限系统真实状态分开回报（缺前台/缺后台两种 reason，Dart 对应引导）
        val ctx = context
        val fine = fineGranted(ctx)
        val bg = backgroundGranted(ctx)
        val detail = mapOf("fine" to (if (fine) "granted" else "denied"),
                           "background" to (if (bg) "granted" else "denied"))
        if (!fine) {
            val reason = "需要定位权限（使用期间），请在系统设置中授予"
            log("toggle-on rejected: fine=$fine bg=$bg")
            fatal(context, "toggle-on rejected fine=${fine} bg=${bg}")
            return mapOf("ok" to false, "reason" to reason, "detail" to detail)
        }
        if (!bg) {
            val reason = "定位权限已授「使用期间」，还需要「始终允许」：" +
                "系统设置 → 应用 → 恋爱空间 → 位置 → 选择「始终允许」后重试"
            log("toggle-on rejected: fine=$fine bg=$bg")
            fatal(context, "toggle-on rejected fine=${fine} bg=${bg}")
            return mapOf("ok" to false, "reason" to reason, "detail" to detail)
        }
        flushGeneration++
        flushing = false; flushPending = false
        lastSent = null; lastEnqueued = null; lastAccepted = null
        stillMode = false; stillCount = 0; queue.clear()
        debouncer.reset()
        adaptiveStationaryActive = false
        nextFlushAllowedAtElapsed = 0L
        reportedCount = 0; droppedCount = 0; lastError = null
        receivedCount = 0; lastReceivedAt = 0
        // fix7：重开前先清掉可能残留的旧闹钟（上一会话的 stillMode 已归零，
        // 闹钟若还在会在 5 min 后空转一跳）
        cancelHeartbeat(context)
        heartbeatTicks = 0
        lastSentAt = 0; lastFlushAt = 0
        start(context)
        val running = collectorRunning()
        if (running) {
            L1SecureStore.saveSession(context, sessionCookie, baseUrl)
            LocationWatchdog.ensureScheduled(context)
        }
        val reason = if (running) "" else "采集启动失败（前台服务未运行或被系统拒绝），请重启 App 后重试"
        log("toggle-on: running=$running")
        if (!running) fatal(context, "toggle-on start failed (listeners empty)")
        return mapOf("ok" to running, "reason" to reason, "detail" to detail)
    }

    /** 开关态单一事实源查询：服务在跑 + 最近回调计数（页面进入/toggle 后回填）。 */
    fun status(): Map<String, Any?> {
        val db = debouncer.diagnostics()
        return mapOf(
            "running" to collectorRunning(),
            "received" to receivedCount,
            "lastReceivedAt" to lastReceivedAt,
            "queue" to queue.size,
            "reported" to reportedCount,
            "dropped" to droppedCount,
            "still" to stillMode,
            // fix7 诊断：定时器是否挂着 / 实际 tick 次数（真机复验看这两个值，
            // 比只看落库点数更早暴露「闹钟没挂上」）
            "heartbeatArmed" to heartbeatArmed,
            "heartbeatTicks" to heartbeatTicks,
            "debounceState" to db.state.name,
            "anchorLockCount" to db.anchorLockCount,
            "activeLockRadiusM" to db.activeLockRadiusM,
            "activeUnlockRadiusM" to db.activeUnlockRadiusM,
            "droppedAccuracy" to db.droppedAccuracy,
            "droppedSpike" to db.droppedSpike,
            "droppedBounce" to db.droppedBounce,
            "droppedStationary" to db.droppedStationary,
            "backoffStep" to db.backoffStep,
            "error" to lastError,
        )
    }

    /** fatal 日志导出（验证卡导出/分享入口——机主拿得出来才算落盘完成）。 */
    fun exportFatalLog(): Map<String, Any?> {
        val ctx = appContext
        val f = java.io.File(
            (ctx?.getExternalFilesDir(null) ?: ctx?.filesDir), "peer-loc${java.io.File.separator}fatal-native.txt")
        val fatalText = if (f.exists()) f.readText() else ""
        val content = fatalText
        return mapOf("path" to (if (f.exists()) f.absolutePath else ""),
                     "content" to content)
    }

    /**
     * 2.8.0 fix6 B3：电池优化豁免状态（平台 API 读取，不做任何推断）。
     * 设置卡显示「已豁免/未豁免」即读此值；true = 系统已把本 App 列入
     * Doze 白名单（isIgnoringBatteryOptimizations）。
     */
    fun batteryIgnored(context: Context): Boolean = try {
        val pm = context.getSystemService(Context.POWER_SERVICE) as android.os.PowerManager
        pm.isIgnoringBatteryOptimizations(context.packageName)
    } catch (_: Exception) {
        false
    }

    /**
     * 2.8.0 fix6 B3：拉起系统「忽略电池优化」对话框。
     * 返回 true 只代表**意图已送出**，是否豁免由用户在系统弹窗里决定，
     * 真实状态仍以 batteryIgnored() 复读为准（不许用返回值当结论）。
     * 依赖清单权限 REQUEST_IGNORE_BATTERY_OPTIMIZATIONS（普通权限）。
     */
    fun requestIgnoreBattery(context: Context): Boolean = try {
        val intent = android.content.Intent(
            android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
            android.net.Uri.parse("package:${context.packageName}"))
        intent.addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        true
    } catch (_: Exception) {
        false
    }

    private fun notificationsEnabled(context: Context): Boolean = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            nm?.areNotificationsEnabled() ?: true
        } else {
            true
        }
    } catch (_: Exception) {
        true
    }

    private fun findAutoStartIntent(context: Context): Intent? {
        val candidates = listOf(
            ComponentName("com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"),
            ComponentName("com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"),
            ComponentName("com.coloros.safecenter", "com.coloros.safecenter.startupapp.StartupAppListActivity"),
            ComponentName("com.oppo.safe", "com.oppo.safe.permission.startup.StartupAppListActivity"),
            ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.AddWhiteListActivity"),
            ComponentName("com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManagerActivity"),
            ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"),
            ComponentName("com.huawei.systemmanager", "com.huawei.systemmanager.optimize.process.ProtectActivity"),
            ComponentName("com.samsung.android.lool", "com.samsung.android.sm.battery.ui.BatteryActivity"),
        )
        val pm = context.packageManager
        for (cn in candidates) {
            val intent = Intent().setComponent(cn).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            try {
                if (pm.resolveActivity(intent, PackageManager.MATCH_DEFAULT_ONLY) != null) {
                    return intent
                }
            } catch (_: Exception) {}
        }
        return null
    }

    fun permissions(context: Context): Map<String, Any?> {
        val ctx = context.applicationContext ?: context
        val mfg = (Build.MANUFACTURER ?: "").lowercase(Locale.ROOT)
        return mapOf(
            "fine" to fineGranted(ctx),
            "background" to backgroundGranted(ctx),
            "usage" to hasUsageAccess(ctx),
            "notification" to notificationsEnabled(ctx),
            "batteryIgnored" to batteryIgnored(ctx),
            "manufacturer" to mfg,
            "autoStartIntentSupported" to (findAutoStartIntent(ctx) != null),
        )
    }

    fun openAppSettings(context: Context): Boolean = try {
        val intent = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:${context.packageName}"),
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        context.startActivity(intent)
        true
    } catch (_: Exception) {
        false
    }

    fun openNotificationSettings(context: Context): Boolean = try {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            context.startActivity(intent)
            true
        } else {
            openAppSettings(context)
        }
    } catch (_: Exception) {
        openAppSettings(context)
    }

    fun openAutoStartSettings(context: Context): Boolean {
        val intent = findAutoStartIntent(context) ?: return false
        return try {
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    fun requestLocationPermissionAsync(
        context: Context,
        background: Boolean,
        result: MethodChannel.Result,
    ) {
        val ctx = context.applicationContext ?: context
        if (!background && fineGranted(ctx)) {
            result.success(true)
            return
        }
        if (background && (backgroundGranted(ctx) || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q)) {
            result.success(true)
            return
        }
        val act = activityRef?.get()
        if (act == null) {
            result.success(false)
            return
        }
        pendingPermResult?.success(false)
        val reqCode = if (!background) 2871 else 2872
        pendingPermResult = result
        pendingPermCode = reqCode
        try {
            if (!background) {
                ActivityCompat.requestPermissions(
                    act,
                    arrayOf(
                        Manifest.permission.ACCESS_FINE_LOCATION,
                        Manifest.permission.ACCESS_COARSE_LOCATION,
                    ),
                    reqCode,
                )
            } else {
                ActivityCompat.requestPermissions(
                    act,
                    arrayOf(Manifest.permission.ACCESS_BACKGROUND_LOCATION),
                    reqCode,
                )
            }
        } catch (_: Exception) {
            pendingPermResult = null
            pendingPermCode = 0
            result.success(false)
        }
    }

    fun requestNotificationPermissionAsync(context: Context, result: MethodChannel.Result) {
        val ctx = context.applicationContext ?: context
        if (notificationsEnabled(ctx)) {
            result.success(true)
            return
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val act = activityRef?.get()
            if (act != null) {
                pendingPermResult?.success(false)
                pendingPermResult = result
                pendingPermCode = 2873
                try {
                    ActivityCompat.requestPermissions(
                        act,
                        arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                        2873,
                    )
                    return
                } catch (_: Exception) {
                    pendingPermResult = null
                    pendingPermCode = 0
                }
            }
        }
        openNotificationSettings(context)
        result.success(false)
    }

    fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ): Boolean {
        if (requestCode !in setOf(2871, 2872, 2873)) return false
        val granted = PermissionRequestGate.isGranted(requestCode, permissions, grantResults)
        if (pendingPermCode == requestCode) {
            pendingPermResult?.success(granted)
            pendingPermResult = null
            pendingPermCode = 0
        }
        return true
    }

    /**
     * 分支 B 诊断（2026-11-29）：并排给出两种取法的签名 SHA1。
     *
     * 高德 SDK 走的是 `GET_SIGNATURES`（v1 语义）那一串去拼 scode；而我们的
     * APK 是 **v2-only**（无 v1/JAR 签名），Android 17 + targetSdk 36 上两条 API
     * 的返回值不一定等价 —— 这是「配置全对却 INVALID_USER_SCODE」的头号嫌疑。
     */
    fun signatureCheck(context: Context): Map<String, Any?> {
        val ctx = context.applicationContext ?: context
        val pkg = ctx.packageName
        fun sha1Hex(bytes: ByteArray?): String {
            if (bytes == null || bytes.isEmpty()) return ""
            val md = java.security.MessageDigest.getInstance("SHA-1")
            return md.digest(bytes).joinToString(":") { String.format("%02X", it) }
        }
        var v1 = ""
        var v2 = ""
        try {
            @Suppress("DEPRECATION")
            val pi = ctx.packageManager.getPackageInfo(pkg, android.content.pm.PackageManager.GET_SIGNATURES)
            v1 = sha1Hex(pi.signatures?.firstOrNull()?.toByteArray())
        } catch (_: Throwable) {}
        try {
            if (android.os.Build.VERSION.SDK_INT >= 28) {
                val pi = ctx.packageManager.getPackageInfo(
                    pkg, android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES)
                v2 = sha1Hex(pi.signingInfo?.apkContentsSigners?.firstOrNull()?.toByteArray())
            }
        } catch (_: Throwable) {}
        val key = AmapLocSource.readApiKey(ctx)
        val out = mapOf(
            "package" to pkg,
            "sigV1" to v1,
            "sigV2" to v2,
            "sameSig" to (v1.isNotEmpty() && v1 == v2),
            "keyLen" to (key?.length ?: 0),
            "keyHead" to (key?.take(4) ?: ""),
            "keyTail" to (key?.takeLast(4) ?: ""),
        )
        // 落盘一份：手机连着电脑时 adb 直接取，不必读屏幕
        try {
            val dir = java.io.File(ctx.getExternalFilesDir(null), "peer-loc")
            if (!dir.exists()) dir.mkdirs()
            java.io.File(dir, "signature-check.txt").writeText(
                "[${System.currentTimeMillis()}] pkg=$pkg\n" +
                "sigV1=$v1\nsigV2=$v2\nsame=${v1.isNotEmpty() && v1 == v2}\n" +
                "keyLen=${key?.length ?: 0} key=${key?.let { it.take(4) + "…" + it.takeLast(4) } ?: "(none)"}\n")
        } catch (_: Throwable) {}
        return out
    }

    internal fun recordWatchdogDiagnostics(
        atMs: Long, expectedOn: Boolean?, running: Boolean?, action: String,
    ) = LocationRecoveryDiagnostics.recordWatchdog(
        atMs, expectedOn, running, action, lastReceivedAt, lastFlushWallMs,
    )

    fun diagnostics(context: Context): Map<String, Any?> {
        val ctx = context.applicationContext ?: context
        // Keep the previous installation's evidence readable without reviving C2 work.
        val previousSamples = ctx.getSharedPreferences("peer_loc_sample", Context.MODE_PRIVATE)
        return mapOf(
            "location" to status(),
            "state" to stateStatus(),
            "usage" to usageStatus(ctx),
            "permissions" to permissions(ctx),
            "map" to AmapDiagnostics.snapshot(),
            "signature" to signatureCheck(ctx),
            "lastFlushAt" to lastFlushWallMs,
            "locationRecovery" to LocationRecoveryDiagnostics.snapshot(lastReceivedAt, lastFlushWallMs),
            "lastStateEmitAt" to reports.lastStateEmitMs,
            "lastUsagePullAt" to reports.lastUsagePullMs,
            "lastUsageEmitAt" to reports.lastUsageEmitMs,
            "lastUsageRawCount" to reports.lastUsageRawCount,
            "policySummary" to reports.lastPolicySummary,
            "policyHalted" to reports.policyHalted,
            // 2.8.10 换源诊断三项（验收要读）
            "locationSource" to readLocationSource(ctx),
            "amapNewFixes" to AmapLocSource.stats()["newFixes"],
            "amapDropped" to AmapLocSource.stats()["dropped"],
            // 2.9.1 频率自适应：当前档位（慢/中/快）
            "locBand" to AmapLocSource.stats()["band"],
            "locIntervalMs" to AmapLocSource.stats()["intervalMs"],
            "sampleIntervalMin" to previousSamples.getInt("sample_interval_min", 30),
            "lastSampleAtMs" to previousSamples.getLong("last_sample_wall_ms", 0L),
            "lastSampleTrigger" to previousSamples.getString("last_sample_trigger", ""),
            "lastSampleAcc" to previousSamples.getFloat("last_sample_acc", -1f).toDouble(),
            "lastSampleSrc" to previousSamples.getString("last_sample_src", ""),
            "nextSampleAtMs" to previousSamples.getLong("next_sample_wall_ms", 0L),
            "todayPointsCount" to previousSamples.getInt("today_pts", 0),
            "todayRefreshCount" to previousSamples.getInt("today_refresh", 0),
        )
    }

    /** 原生侧 fatal 落盘（注册类/采集类问题堆栈原文，logcat 截断兜底）。 */
    private fun fatal(context: Context, msg: String) {
        try {
            val dir = java.io.File(context.getExternalFilesDir(null), "peer-loc")
            if (!dir.exists()) dir.mkdirs()
            java.io.File(dir, "fatal-native.txt").appendText(
                "[${System.currentTimeMillis()}] $msg\n")
        } catch (_: Exception) {}
    }

    /**
     * 零新解看门狗（修复令第 2 项）：高德启动成功 ≠ 真在产点。
     * 挂一次延迟检查（2 个采样周期 + 2 s 余量），若届时仍零新解且零回调：
     * 写 fatal 留痕 → 停高德 → 回退原生启动（把源偏好也改回 native，免得重启又撞同一坑）。
     */
    private fun armAmapZeroFixWatchdog(context: Context) {
        val ctx = context.applicationContext ?: context
        val delay = AmapLocSource.INTERVAL_MS * 2 + 2_000L
        sourceCheck.arm(delay) {
            val st = AmapLocSource.stats()
            val fixes = (st["newFixes"] as? Int) ?: 0
            val callbacks = (st["callbacks"] as? Int) ?: 0
            if (!AmapZeroFixGate.shouldFallback(delay, AmapLocSource.INTERVAL_MS, fixes, callbacks)) return@arm
            if (!collectorRunning()) return@arm  // 已被用户关掉，不折腾
            fatal(ctx, "amap zero-fix fallback: 2 intervals elapsed, fixes=0 callbacks=0")
            log("amap zero-fix -> fallback native")
            writeLocationSource(ctx, SOURCE_NATIVE)
            AmapLocSource.stop()
            start(ctx)
        }
    }

    @Synchronized
    fun start(context: Context) {
        LocationWatchdog.cancelPointSchedule(context)
        appContext = context.applicationContext
        if (collectorRunning()) return
        sourceCheck.cancel()
        val reason = startReason(context)
        if (reason != null) {
            log("start denied: $reason")
            return
        }
        // 2.8.10 换源：默认高德连续定位；开关切 native 或高德起不来则走现行原生链
        if (readLocationSource(context) == SOURCE_AMAP) {
            val started = AmapLocSource.start(context) { lat, lng, acc, speed, timeMs ->
                // 已经是 GCJ-02（WGS84 已在 AmapLocSource 里按现行口径转过），
                // 这里 provider=amap 让下游知道不做二次转换
                onLocation(AmapLocSource.toLocation(lat, lng, acc, speed, timeMs), providerOverride = SOURCE_AMAP)
            }
            if (started) {
                ensureHeartbeatReceiver(context)
                updateAdaptiveSampling(debouncer.state)
                log("start: primary=amap interval=${AmapLocSource.INTERVAL_MS}ms")
                armAmapZeroFixWatchdog(context)
                return
            }
            log("start: amap unavailable -> fallback native")
        }
        val manager = context.getSystemService(Context.LOCATION_SERVICE) as LocationManager
        lm = manager
        val listener = LocationListener { onLocation(it) }
        listeners.add(listener)
        // fix7：心跳广播接收器随采集会话注册/注销（不写清单——本仓库约定
        // 只动这一处原生文件；进程由 FGS 保活，动态接收器足够）
        ensureHeartbeatReceiver(context)
        try {
            manager.requestLocationUpdates(
                LocationManager.GPS_PROVIDER,
                LocationDebounceConfig.MOVING_MIN_TIME_MS,
                LocationDebounceConfig.MOVING_MIN_DISTANCE_M,
                listener,
                Looper.getMainLooper())
            manager.requestLocationUpdates(
                LocationManager.NETWORK_PROVIDER,
                LocationDebounceConfig.MOVING_MIN_TIME_MS,
                LocationDebounceConfig.MOVING_MIN_DISTANCE_M,
                listener,
                Looper.getMainLooper())
            manager.requestLocationUpdates(
                LocationManager.PASSIVE_PROVIDER, 0L, 0f, listener, Looper.getMainLooper())
            adaptiveStationaryActive = false
            log("started: gps+network+passive (30m/30s adaptive; passive 0/0)")
        } catch (e: Exception) {
            log("start partial-error: ${e.message}") // provider 被系统关闭不整体失败
        }
    }

    /**
     * 2.9.1 频率自适应（补令第 3 项）：原生回退链的 minTime 跟随同一档表。
     *
     * 与既有 `updateAdaptiveSampling` 的关系：后者只管「静止/移动」二态切换
     * （静止停 GPS 省电、移动恢复），本方法只管移动态下的**间隔分档**；
     * 两者正交，不打架——静止锁定优先（不切档），恢复移动后按速度重新选档。
     */
    private fun applyNativeIntervalForBand(band: AdaptiveIntervalGate.Band) {
        val manager = lm ?: return
        val listener = listeners.firstOrNull() ?: return
        if (adaptiveStationaryActive) return  // 静止锁定中不动 minTime
        val minTime = band.intervalMs
        if (minTime == lastNativeMinTime) return
        try {
            manager.removeUpdates(listener)
            manager.requestLocationUpdates(
                LocationManager.GPS_PROVIDER, minTime,
                LocationDebounceConfig.MOVING_MIN_DISTANCE_M, listener, Looper.getMainLooper())
            manager.requestLocationUpdates(
                LocationManager.NETWORK_PROVIDER, minTime,
                LocationDebounceConfig.MOVING_MIN_DISTANCE_M, listener, Looper.getMainLooper())
            manager.requestLocationUpdates(
                LocationManager.PASSIVE_PROVIDER, 0L, 0f, listener, Looper.getMainLooper())
            lastNativeMinTime = minTime
            log("native interval -> ${band.label} (${minTime}ms)")
        } catch (e: Exception) {
            log("native interval switch failed: ${e.message}")
        }
    }

    @Volatile
    private var lastNativeMinTime = LocationDebounceConfig.MOVING_MIN_TIME_MS

    /** 乙·自适应采样切换：STATIONARY_LOCKED 停 GPS 省电，仅留 NETWORK+PASSIVE 唤醒；MOVING 恢复 GPS。 */
    private fun updateAdaptiveSampling(target: DebounceState) {
        val manager = lm ?: return
        val listener = listeners.firstOrNull() ?: return
        if (target == DebounceState.STATIONARY_LOCKED && !adaptiveStationaryActive) {
            try {
                manager.removeUpdates(listener)
                manager.requestLocationUpdates(
                    LocationManager.NETWORK_PROVIDER,
                    LocationDebounceConfig.MOVING_MIN_TIME_MS,
                    LocationDebounceConfig.MOVING_MIN_DISTANCE_M,
                    listener,
                    Looper.getMainLooper())
                manager.requestLocationUpdates(
                    LocationManager.PASSIVE_PROVIDER, 0L, 0f, listener, Looper.getMainLooper())
                adaptiveStationaryActive = true
                log("adaptive -> STATIONARY_LOCKED (gps off, network+passive wakeup)")
            } catch (e: Exception) {
                log("adaptive stationary switch failed: ${e.message}")
            }
        } else if (target == DebounceState.MOVING && adaptiveStationaryActive) {
            try {
                manager.removeUpdates(listener)
                manager.requestLocationUpdates(
                    LocationManager.GPS_PROVIDER,
                    LocationDebounceConfig.MOVING_MIN_TIME_MS,
                    LocationDebounceConfig.MOVING_MIN_DISTANCE_M,
                    listener,
                    Looper.getMainLooper())
                manager.requestLocationUpdates(
                    LocationManager.NETWORK_PROVIDER,
                    LocationDebounceConfig.MOVING_MIN_TIME_MS,
                    LocationDebounceConfig.MOVING_MIN_DISTANCE_M,
                    listener,
                    Looper.getMainLooper())
                manager.requestLocationUpdates(
                    LocationManager.PASSIVE_PROVIDER, 0L, 0f, listener, Looper.getMainLooper())
                adaptiveStationaryActive = false
                log("adaptive -> MOVING (gps+network+passive restored)")
            } catch (e: Exception) {
                log("adaptive moving switch failed: ${e.message}")
            }
        }
    }

    @Synchronized
    fun stop() {
        flushGeneration++
        sourceCheck.cancel()
        // fix7：先摘闹钟与接收器（任何一条退出路径都必须取消，防泄漏/空转）
        cancelHeartbeat(appContext)
        unregisterHeartbeatReceiver()
        AmapLocSource.stop()
        // 原实现是 `val manager = lm ?: return` 提前返回，导致 lm 为空时
        // 不清理状态；这里改成「有就摘监听、无论如何清状态」
        val manager = lm
        if (manager != null) {
            for (l in listeners) { try { manager.removeUpdates(l) } catch (_: Exception) {} }
        }
        listeners.clear(); lm = null; queue.clear(); lastSent = null
        lastEnqueued = null; lastAccepted = null; lastSentAt = 0; lastFlushAt = 0
        debouncer.reset()
        adaptiveStationaryActive = false
        nextFlushAllowedAtElapsed = 0L
        stillMode = false; stillCount = 0; heartbeatTicks = 0
        flushing = false; flushPending = false
        log("stopped (queue cleared, heartbeat alarm cancelled)")
    }

    // 保留现有原生调用入口和同步边界。
    @Synchronized
    fun toggleState(context: Context, enable: Boolean): Map<String, Any?> =
        reports.toggleState(context, enable)

    fun stateStatus(): Map<String, Any?> =
        reports.stateStatus()

    fun hasUsageAccess(ctx: Context): Boolean =
        reports.hasUsageAccess(ctx)

    fun usageStatus(ctx: Context): Map<String, Any?> =
        reports.usageStatus(ctx)

    fun installedApps(ctx: Context): Map<String, Any?> =
        reports.installedApps(ctx)

    fun openUsageSettings(ctx: Context): Boolean =
        reports.openUsageSettings(ctx)

    @Synchronized
    fun toggleUsage(ctx: Context, enable: Boolean): Map<String, Any?> =
        reports.toggleUsage(ctx, enable)

    fun pullUsage(ctx: Context): Map<String, Any?> =
        reports.pullUsage(ctx)

    @Synchronized
    fun applyPolicy(ctx: Context, policy: Map<String, Any?>): Map<String, Any?> =
        reports.applyPolicy(ctx, policy)

    fun syncUsageDays(
        ctx: Context,
        days: Int = 7,
        tzId: String = "Asia/Shanghai",
    ): Map<String, Any?> =
        reports.syncUsageDays(ctx, days, tzId)

    // ── fix7：静止心跳真定时器（AlarmManager + 动态接收器）──────────────

    private fun heartbeatIntent(ctx: Context): PendingIntent {
        val intent = Intent(HEARTBEAT_ACTION).setPackage(ctx.packageName)
        return PendingIntent.getBroadcast(
            ctx, HEARTBEAT_REQUEST_CODE, intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
    }

    private fun ensureHeartbeatReceiver(ctx: Context) {
        if (heartbeatReceiver != null) return
        val r = object : BroadcastReceiver() {
            override fun onReceive(c: Context?, intent: Intent?) {
                if (intent?.action == HEARTBEAT_ACTION) onHeartbeatTick()
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                ctx.registerReceiver(r, IntentFilter(HEARTBEAT_ACTION),
                    Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                ctx.registerReceiver(r, IntentFilter(HEARTBEAT_ACTION))
            }
            heartbeatReceiver = r
            log("heartbeat receiver registered")
        } catch (e: Exception) {
            log("heartbeat receiver register failed: ${e.message}")
            fatal(ctx, "heartbeat receiver register failed: ${e.message}")
        }
    }

    private fun unregisterHeartbeatReceiver() {
        val r = heartbeatReceiver ?: return
        heartbeatReceiver = null
        try { appContext?.unregisterReceiver(r) } catch (_: Exception) {}
        log("heartbeat receiver unregistered")
    }

    /**
     * 挂下一次心跳。`ELAPSED_REALTIME_WAKEUP` 不受用户改时间影响；
     * `setAndAllowWhileIdle` 是 Doze 下唯一能穿透的闹钟档（深度 idle 会被
     * 节流到约 9–15 min 一次，验收口径 ≤30 min 仍满足）。
     *
     * fix8：锚点恒为 `lastSentAt + HEARTBEAT_MS`（不按 tick 时刻累加，避免
     * 漂移）；锚点已过则最早 1 s 后触发。同目标时刻重复调用只 set 一次。
     */
    private fun activeHeartbeatWindowMs(): Long =
        if (debouncer.state == DebounceState.STATIONARY_LOCKED) {
            LocationDebounceConfig.STATIONARY_HEARTBEAT_MS
        } else {
            STILL_HEARTBEAT_MS
        }

    private fun scheduleHeartbeat(ctx: Context) {
        val am = ctx.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        val now = SystemClock.elapsedRealtime()
        val at = HeartbeatGate.nextArmAt(now, lastSentAt, windowMs = activeHeartbeatWindowMs())
        if (heartbeatArmed && armedTarget == at) return
        try {
            am.setAndAllowWhileIdle(AlarmManager.ELAPSED_REALTIME_WAKEUP, at, heartbeatIntent(ctx))
            heartbeatArmed = true
            armedTarget = at
            log("heartbeat alarm armed (in ${(at - now) / 1000}s)")
        } catch (e: Exception) {
            heartbeatArmed = false
            log("heartbeat alarm arm failed: ${e.message}")
        }
    }

    private fun cancelHeartbeat(ctx: Context?) {
        heartbeatArmed = false
        armedTarget = 0
        val c = ctx ?: appContext ?: return
        val am = c.getSystemService(Context.ALARM_SERVICE) as? AlarmManager ?: return
        try {
            am.cancel(heartbeatIntent(c))
            log("heartbeat alarm cancelled")
        } catch (_: Exception) {
        }
    }

    /** 采集中且有历史定位就维持闹钟（fix8 无回调兜底：不再要求 stillMode）。 */
    private fun maybeArmHeartbeat() {
        val ctx = appContext ?: return
        val running = collectorRunning()
        val hasHistory = HeartbeatGate.hasHistory(lastAccepted != null, lastSent != null)
        if (!HeartbeatGate.shouldArm(running, hasHistory)) return
        scheduleHeartbeat(ctx)
    }

    /**
     * 闹钟 tick（主线程 = BroadcastReceiver.onReceive，与 onLocation 同线程，
     * 故 lastSentAt/stillMode/lastAccepted 无需加锁，天然串行）。
     *
     * fix8：不再要求 stillMode——只要**距上次上报满一个窗口**就产心跳点，
     * 这样「刚移动完立刻息屏」也能靠闹钟续上；窗口未满说明期间有正常回调，
     * 不补点、只按 `lastSentAt + HEARTBEAT_MS` 续挂。
     */
    @Synchronized
    private fun onHeartbeatTick() {
        heartbeatArmed = false
        heartbeatTicks++
        reports.onHeartbeat()
        val ctx = appContext
        val running = collectorRunning()
        val hasHistory = HeartbeatGate.hasHistory(lastAccepted != null, lastSent != null)
        val now = SystemClock.elapsedRealtime()
        // 停采即收摊（开关关闭 / 422 自愈 / stop()）
        if (HeartbeatGate.shouldEndArm(running)) {
            log("hb tick: end arm (running=$running)")
            return
        }
        val winMs = activeHeartbeatWindowMs()
        if (!HeartbeatGate.shouldEmitOnTick(
                running, hasHistory, HeartbeatGate.due(now, lastSentAt, windowMs = winMs))) {
            // 本窗口已有回调出点（或尚无历史定位）→ 不补点，只按锚点续挂
            log("hb tick: gated (${(now - lastSentAt) / 1000}s < ${winMs / 1000}s) -> re-arm")
            ctx?.let { scheduleHeartbeat(it) }
            return
        }
        emitHeartbeat(now)
        ctx?.let { scheduleHeartbeat(it) }
    }

    /**
     * 心跳出点：STATIONARY_LOCKED 优先沿用锁定的真实锚点；
     * 否则沿用 [lastAccepted]（acc ≤ 50 的最后入点定位）造轨迹点；
     * 无历史点时只保鲜 latest。两者都做「刷新 lastSent + 立即 flush」，
     * 保证对方端最后在线不冻结。
     */
    /**
     * 心跳补点的源标识（Muse 2026-12-01 裁定）：跟随**派生源点**的来源，
     * 取不到再跟随当前生效源。
     *
     * 为什么不能写死 native：心跳点派生自 `lastAccepted`（最近一次已接受的真实定位），
     * 高德生效时它就是 amap 点；一律记 native 会污染按 src 的统计与分源滤波
     * （12-01 对账里 41 条 native 全是心跳点，就是这个错）。
     */
    private fun heartbeatProvider(): String {
        val fromDerived = lastAccepted?.optString("provider")
        val current = appContext?.let { readLocationSource(it) } ?: SOURCE_NATIVE
        return HeartbeatProviderGate.pick(fromDerived, current)
    }

    private fun emitHeartbeat(atElapsed: Long) {
        val nowMs = System.currentTimeMillis()
        val lockedFix = debouncer.heartbeatFix(nowMs)
        // 口径二次校验：来源必须是 acc ≤ 50 的入点定位（[lastAccepted] 本来
        // 只存这类，这里是防将来有人改 lastAccepted 的写入条件）
        val src = lastAccepted?.takeIf {
            HeartbeatGate.heartbeatSourceAllowed(it.getDouble("acc"), ACC_LATEST_ONLY_M)
        }
        val prev = lastSent
        if (lockedFix == null && src == null && prev == null) {
            // 冷启动即静止且无任何历史定位：不造假点（下个 tick 再说）
            log("hb tick: cold start without any fix -> skip")
            return
        }
        val pn = places.cachedPlaceName
        val hbLat: Double
        val hbLng: Double
        if (lockedFix != null) {
            val point = JSONObject().apply {
                put("id", "pl-hb-$nowMs")
                put("ts", nowMs.toDouble())
                put("lat", lockedFix.lat)
                put("lng", lockedFix.lng)
                put("acc", lockedFix.acc)
                put("speed", 0.0)
                put("provider", heartbeatProvider())
                if (pn.isNotEmpty()) put("place_name", pn)
            }
            enqueue(point)
            lastEnqueued = point
            hbLat = lockedFix.lat
            hbLng = lockedFix.lng
            log("hb tick: locked anchor enqueued (acc=${lockedFix.acc})")
        } else if (src != null) {
            val point = JSONObject().apply {
                put("id", "pl-hb-$nowMs")
                put("ts", nowMs.toDouble())
                put("lat", src.getDouble("lat"))
                put("lng", src.getDouble("lng"))
                put("acc", src.getDouble("acc"))
                put("speed", 0.0) // 静止心跳，速度按 0 记
                put("provider", heartbeatProvider())
                if (pn.isNotEmpty()) put("place_name", pn)
            }
            enqueue(point)
            lastEnqueued = point
            hbLat = src.getDouble("lat")
            hbLng = src.getDouble("lng")
            log("hb tick: point enqueued (acc=${src.getDouble("acc")})")
        } else {
            hbLat = prev!!.getDouble("lat")
            hbLng = prev.getDouble("lng")
            log("hb tick: no acc<=50 history -> latest only (${prev.optDouble("battery", -1.0)})")
        }
        val lat = hbLat
        val lng = hbLng
        lastSent = JSONObject().apply {
            put("lat", lat); put("lng", lng)
            put("battery", readBattery()); put("charging", readCharging())
            put("net", readNet()); put("wifi", readWifi())
            if (pn.isNotEmpty()) put("place_name", pn)
            put("ts", nowMs.toDouble())
        }
        lastSentAt = atElapsed
        // 直连 flush：queue 可能为空（只保鲜 latest），flush 已允许空 points 载荷
        flush()
    }

    // ── 采集与判定 ──────────────────────────────────────────────────────

    private fun onLocation(location: Location, providerOverride: String? = null) {
        // 同上兜底：定位到达时顺手校准一次网络状态（真变化才会发）
        reports.refreshNetwork()
        receivedCount++
        lastReceivedAt = System.currentTimeMillis()
        appContext?.let { places.maybeGeocodeAsync(it, location.latitude, location.longitude) }
        val acc = if (location.hasAccuracy()) location.accuracy.toDouble() else 9999.0
        // 高德点已是 GCJ-02（AmapLocSource 里 WGS84 才转），此处不许再转一次
        val gcj = if (providerOverride == SOURCE_AMAP) {
            location.latitude to location.longitude
        } else {
            wgs84ToGcj02(location.latitude, location.longitude)
        }
        val rawSpeed = if (location.hasSpeed()) location.speed.toDouble() else null
        // 2.9.1 频率自适应：速度样本驱动同一档表（高德/原生共用一套选档逻辑），
        // 静止锁定中不切档（去抖状态优先）。
        if (debouncer.state.name != "STATIONARY_LOCKED") {
            AmapLocSource.onSpeedSample(rawSpeed)
            // 原生回退态：把当前档同步到原生 minTime
            if (providerOverride != SOURCE_AMAP) {
                applyNativeIntervalForBand(AmapLocSource.currentBand())
            }
        }
        val outcome = debouncer.process(
            RawFix(
                lat = gcj.first,
                lng = gcj.second,
                acc = acc,
                speed = rawSpeed,
                timeMs = location.time,
            ),
        )
        val debounceTag = when (outcome) {
            is DebounceOutcome.Emit -> if (outcome.isAnchor) "emit_anchor" else "emit_move"
            is DebounceOutcome.Drop -> "drop_${outcome.reason.name.lowercase(Locale.ROOT)}"
        }
        updateAdaptiveSampling(debouncer.state)
        when (outcome) {
            is DebounceOutcome.Drop -> {
                if (outcome.reason != DropReason.STATIONARY_ABSORBED) {
                    droppedCount++
                }
                if (outcome.state == DebounceState.STATIONARY_LOCKED) {
                    stillMode = true
                }
                log("debounce drop: ${outcome.reason} state=${outcome.state} acc=${acc}m")
                maybeArmHeartbeat()
                return
            }
            is DebounceOutcome.Emit -> {
                val f = outcome.fix
                stillMode = (outcome.state == DebounceState.STATIONARY_LOCKED)
                if (!stillMode) stillCount = 0
                val pn = places.cachedPlaceName
                val point = JSONObject().apply {
                    put("id", "pl-${f.timeMs}")
                    put("ts", f.timeMs.toDouble())
                    put("lat", f.lat)
                    put("lng", f.lng)
                    put("acc", f.acc)
                    put("speed", f.speed ?: 0.0)
                    // 2.8.10：标源（后端按源取精度门的前置条件）
                    put("provider", providerOverride ?: SOURCE_NATIVE)
                    if (pn.isNotEmpty()) put("place_name", pn)
                }
                if (f.acc <= ACC_LATEST_ONLY_M) {
                    enqueue(point)
                    lastAccepted = JSONObject().apply {
                        put("lat", f.lat); put("lng", f.lng); put("acc", f.acc)
                    }
                }
                lastEnqueued = point
                lastSent = JSONObject().apply {
                    put("lat", f.lat); put("lng", f.lng)
                    put("battery", readBattery()); put("charging", readCharging())
                    put("net", readNet()); put("wifi", readWifi())
                    if (pn.isNotEmpty()) put("place_name", pn)
                    put("ts", System.currentTimeMillis().toDouble())
                }
                lastSentAt = SystemClock.elapsedRealtime()
                maybeArmHeartbeat()
                maybeFlush()
            }
        }
    }

    private fun enqueue(point: JSONObject) {
        // 「仅街区」档：入队前就把坐标圆整到 0.005°（≈500m）——
        // 端侧先行是隐私优先，服务端还会再兜一次（两道都不许漏）。
        if (reports.gridStreet) {
            try {
                point.put("lat", UsageGates.gridRound(point.getDouble("lat")))
                point.put("lng", UsageGates.gridRound(point.getDouble("lng")))
            } catch (e: Exception) {
                log("grid round failed: ${e.message}")
            }
        }
        while (queue.size >= QUEUE_MAX) { queue.removeFirst(); log("queue overflow -> drop oldest") }
        queue.addLast(point)
        log("enqueued (n=${queue.size})")
    }

    private fun maybeFlush() {
        if (lastSent == null) return
        val now = SystemClock.elapsedRealtime()
        if (nextFlushAllowedAtElapsed > 0L && now < nextFlushAllowedAtElapsed) return
        val due = queue.size >= BATCH_MAX ||
            (queue.isNotEmpty() && now - lastFlushAt >= BATCH_FLUSH_MS)
        if (due) flush()
    }

    // ── 原生上报（HttpURLConnection 零依赖）────────────────────────────

    /**
     * fix7：允许 **空 points 载荷**——心跳 tick 只保鲜 latest 时队列为空，
     * 也要把 latest 送出去（否则断档期间对方端「最后在线」冻结）。
     * 后端 `POST /api/peer/location` 对空 points 合法（`body.get('points') or []`
     * → 循环空转，只写 latest）。
     *
     * fix8：单飞 + 主线程快照。
     * · 在途请求只允许一个（`flushing`）；在途期间的新请求只置 `flushPending`，
     *   由收尾回调补发一轮——原实现会 spawn 多个线程取同一批，各自按
     *   batch.length() 累加 `reportedCount`，导致卡面「已报」虚高。
     * · `queue` 是 ArrayDeque，不能被主线程写、后台线程读。这里在 main
     *   线程切片成 id 列表 + 已序列化的 payload 字符串，后台线程只见快照。
     */
    private fun flush() {
        if (!FlushGate.canStart(flushing)) {
            flushPending = true
            log("flush skipped: in-flight -> pending")
            return
        }
        val urlBase = baseUrl ?: return
        val cookie = sessionCookie ?: return
        if (queue.isEmpty() && lastSent == null) return

        // ── main 线程快照（此后不再碰 queue / lastSent）──────────────
        val n = minOf(BATCH_MAX, queue.size)
        val ids = ArrayList<String>(n)
        val pts = JSONArray()
        var i = 0
        for (p in queue) {
            if (i++ >= n) break
            ids.add(p.optString("id"))
            pts.put(p)
        }
        // lastSent 是会被重新赋值的可变对象 → 深拷贝一份字符串再解析
        val latestCopy = lastSent?.let {
            runCatching { JSONObject(it.toString()) }.getOrNull()
        }
        val payload = JSONObject().apply {
            put("points", pts)
            if (latestCopy != null) put("latest", latestCopy)
        }.toString()

        val generation = flushGeneration
        flushing = true
        flushPending = false
        Thread {
            var ok = false
            var accepted = 0
            var selfHeal = false
            var authRevoked = false
            var failure: String? = null
            var connection: HttpURLConnection? = null
            try {
                val conn = URL("$urlBase/api/peer/location").openConnection() as HttpURLConnection
                connection = conn
                conn.instanceFollowRedirects = false
                conn.requestMethod = "POST"
                conn.connectTimeout = 10_000
                conn.readTimeout = 15_000
                conn.doOutput = true
                conn.setRequestProperty("Content-Type", "application/json")
                conn.setRequestProperty("Cookie", cookie)
                conn.setRequestProperty("X-Love-Space", "1")
                OutputStreamWriter(conn.outputStream, Charsets.UTF_8).use { it.write(payload) }
                val code = conn.responseCode
                if (code in 200..299) {
                    val receipt = JSONObject(conn.inputStream.bufferedReader().use { it.readText() })
                    val count = FlushGate.confirmedCount(receipt.opt("ok"), receipt.opt("accepted"), ids.size)
                    if (count == null) {
                        failure = "invalid location receipt"
                    } else {
                        accepted = count
                        ok = true
                    }
                } else {
                    failure = "HTTP $code"
                    // 上报者开关关闭 422 或会话失效 401 → 端上自愈：停报、清队列、清安全凭据并取消看门狗
                    if (code == 422) selfHeal = true
                    if (code == 401) {
                        selfHeal = true
                        authRevoked = true
                    }
                }
            } catch (e: Exception) {
                failure = e.javaClass.simpleName
            } finally {
                runCatching { connection?.disconnect() }
            }
            // 收尾一律回 main 线程：先放锁，再按快照处理队列与计数
            handler.post {
                if (generation != flushGeneration) return@post
                lastError = failure
                flushing = false
                if (selfHeal) {
                    queue.clear()
                    stop()
                    val ctx = appContext
                    if (ctx != null) {
                        L1SecureStore.clearAll(ctx)
                        LocationWatchdog.cancelWatchdog(ctx)
                    }
                    if (authRevoked) sessionCookie = null
                    log(if (authRevoked) "401 -> self-heal: stop, clear credentials & cancel watchdog"
                        else "422 -> self-heal: stop, clear persisted expected_on & cancel watchdog")
                } else if (ok) {
                    // 按快照 id 从队头移除（只删本次提交的；队头已变则停手）
                    for (id in ids) {
                        val head = queue.firstOrNull() ?: break
                        if (head.optString("id") != id) break
                        queue.removeFirst()
                    }
                    reportedCount += accepted
                    lastFlushAt = SystemClock.elapsedRealtime()
                    lastFlushWallMs = System.currentTimeMillis()
                    debouncer.recordSuccess()
                    nextFlushAllowedAtElapsed = 0L
                    log("flush ok n=${ids.size} accepted=$accepted " +
                        "(reported=$reportedCount, queue=${queue.size})")
                } else {
                    val delayMs = debouncer.recordFailure()
                    nextFlushAllowedAtElapsed = SystemClock.elapsedRealtime() + delayMs
                    log("flush fail (queue=${queue.size}) backoff=${delayMs / 1000}s err=$lastError")
                }
                // 尾随补发：仅在成功路径（失败立即重试会在无网夜空转打点，
                // 留给下一个 tick / 回调再发）
                val tail = FlushGate.shouldTailFlush(
                    flushPending, ok && !selfHeal, collectorRunning())
                flushPending = false
                if (tail) flush()
            }
        }.start()
    }

    // ── 状态附带（读不到给空不报错）────────────────────────────────────

    // 电量/充电：sticky BATTERY_CHANGED 广播（免 receiver 生命周期）
    private fun readBattery(): Int = try {
        val ctx = appContext ?: return -1
        val intent = ctx.registerReceiver(null,
            android.content.IntentFilter(android.content.Intent.ACTION_BATTERY_CHANGED))
        intent?.getIntExtra(android.os.BatteryManager.EXTRA_LEVEL, -1) ?: -1
    } catch (_: Exception) { -1 }

    private fun readCharging(): Boolean = try {
        val ctx = appContext ?: return false
        val intent = ctx.registerReceiver(null,
            android.content.IntentFilter(android.content.Intent.ACTION_BATTERY_CHANGED))
        val status = intent?.getIntExtra(android.os.BatteryManager.EXTRA_STATUS, -1) ?: -1
        status == android.os.BatteryManager.BATTERY_STATUS_CHARGING ||
            status == android.os.BatteryManager.BATTERY_STATUS_FULL
    } catch (_: Exception) { false }

    // 网络类型：ConnectivityManager activeNetwork 能力判定（wifi/cell/none）
    private fun readNet(): String = try {
        val ctx = appContext ?: return ""
        val cm = ctx.getSystemService(Context.CONNECTIVITY_SERVICE) as android.net.ConnectivityManager
        val nw = cm.activeNetwork ?: return "none"
        val caps = cm.getNetworkCapabilities(nw)
        when {
            caps == null -> "none"
            caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) -> "wifi"
            caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) -> "cell"
            else -> "other"
        }
    } catch (_: Exception) { "" }

    // Wi-Fi SSID：定位权限已覆盖读取（读不到给空，不报错）
    private fun readWifi(): String = try {
        val ctx = appContext ?: return ""
        val wifi = ctx.applicationContext.getSystemService(Context.WIFI_SERVICE)
            as android.net.wifi.WifiManager
        val ssid = wifi.connectionInfo?.ssid?.trim('"') ?: ""
        if (ssid.startsWith("<unknown")) "" else ssid
    } catch (_: Exception) { ""
    }

    fun wgs84ToGcj02(lat: Double, lng: Double): Pair<Double, Double> =
        PeerCoordinates.wgs84ToGcj02(lat, lng)
}
