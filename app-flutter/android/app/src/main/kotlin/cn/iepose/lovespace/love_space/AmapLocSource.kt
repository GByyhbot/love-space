package cn.iepose.lovespace.love_space

import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.util.Log
import com.amap.api.location.AMapLocation
import com.amap.api.location.AMapLocationClient
import com.amap.api.location.AMapLocationClientOption
import java.util.Locale
import java.util.concurrent.atomic.AtomicInteger

/**
 * 2.8.10 定位换源 · 高德**连续定位**主源（施工规格 2026-11-30 §1）。
 *
 * 与影子链严格分开，别混：
 * · 已拆除的影子评估链当年用 `setOnceLocation(true)` **单次**定位，
 *   每次采样 start 一次 —— 静止场景下 SDK 只能回 `same_req` 复用解，
 *   这就是那 101 分钟「零新解」的设计来源，**不是高德当主源时的形态**；
 * · 本对象用 `setOnceLocation(false)` **连续**定位，节律与原生链对齐
 *   （`LocationDebounceConfig.MOVING_MIN_TIME_MS` = 30 s）。
 *
 * 生命周期由 `PeerLocNative` 管（start/stop 二选一，原生路径一行不改）。
 */
internal object AmapLocGate {
    const val TYPE_SAME_REQ = 2
    const val TYPE_FIX_CACHE = 4
    const val TYPE_LAST_CACHE = 9

    /** 复用解名单：2=same_req（上次请求结果）、4=fix_cache（定位缓存）、9=last_cache（最近一次缓存）。 */
    fun shouldDrop(locationType: Int): Boolean =
        locationType == TYPE_SAME_REQ ||
            locationType == TYPE_FIX_CACHE ||
            locationType == TYPE_LAST_CACHE

    /** 坐标系分支：只有 WGS84 需要转 GCJ-02，GCJ-02 直用（二次转换会整体偏移）。 */
    fun needsWgs84Conversion(coordType: String?): Boolean =
        (coordType ?: "").uppercase(Locale.ROOT) == AMapLocation.COORD_TYPE_WGS84

    /** 放行类型的中文名（诊断/回执用）。 */
    fun typeName(code: Int): String = when (code) {
        1 -> "gps"
        2 -> "same_req"
        4 -> "fix_cache"
        5 -> "wifi"
        6 -> "cell"
        8 -> "offline"
        9 -> "last_cache"
        11 -> "coarse"
        else -> "type_$code"
    }
}

/**
 * 零新解看门狗（修复令第 2 项）：高德启动成功但一个采样周期都没产出新解 → 判死回退。
 *
 * 判据：`newFixes == 0` 且**没有任何回调** 且 已过 `>= 2 × interval`。
 * 只要有过回调（含 error / 护栏丢弃）就不判死——那说明 SDK 在跑，只是没新解，
 * 归因交给诊断读数，别把「在跑但卡住」和「根本没起来」混为一谈。
 */
internal object AmapZeroFixGate {
    fun shouldFallback(elapsedMs: Long, intervalMs: Long, newFixes: Int, callbacks: Int): Boolean =
        newFixes == 0 && callbacks == 0 && elapsedMs >= intervalMs * 2
}

object AmapLocSource {
    private const val TAG = "AmapLocSource"

    /** 连续模式采样间隔：与原生移动节律同值（30 s），不另 invent。 */
    const val INTERVAL_MS: Long = LocationDebounceConfig.MOVING_MIN_TIME_MS

    @Volatile
    private var client: AMapLocationClient? = null

    /** 新解累计数（护栏放行并交给去抖管线）。 */
    private val newFixes = AtomicInteger(0)

    /** 护栏丢弃累计数（2/4/9）。 */
    private val dropped = AtomicInteger(0)

    /** 错误帧累计数（errCode != 0，不算新解也不算护栏丢弃）。 */
    private val errors = AtomicInteger(0)

    /** 任意回调累计（含 error/护栏丢弃）——零新解看门狗判「有没有动静」用。 */
    private val callbacks = AtomicInteger(0)

    // ── 2.9.1 频率自适应：当前档 + 迟滞计数 ──────────────────────────
    @Volatile
    private var currentBand: AdaptiveIntervalGate.Band = AdaptiveIntervalGate.Band.MEDIUM

    /** 连续落在「目标档」的新解计数（迟滞；目标变了重置）。 */
    @Volatile
    private var consecutiveInTarget = 0

    @Volatile
    private var lastTargetBand: AdaptiveIntervalGate.Band = AdaptiveIntervalGate.Band.MEDIUM

    fun currentBand(): AdaptiveIntervalGate.Band = currentBand

    /**
     * 切档：对活着的客户端 `setLocationOption` 重设间隔，**不停启客户端**——
     * 不得重置零新解看门狗计时、不得让 collectorRunning 闪断（补令第 2 项）。
     */
    fun applyBand(band: AdaptiveIntervalGate.Band) {
        if (band == currentBand) return
        val c = client ?: return
        val opt = AMapLocationClientOption().apply {
            setLocationMode(AMapLocationClientOption.AMapLocationMode.Hight_Accuracy)
            setOnceLocation(false)
            setOnceLocationLatest(false)
            setInterval(band.intervalMs)
            setLocationCacheEnable(false)
            setNeedAddress(false)
            setMockEnable(false)
            setHttpTimeOut(8_000L)
        }
        runCatching { c.setLocationOption(opt) }
            .onSuccess { currentBand = band; Log.i(TAG, "band -> ${band.label} (${band.intervalMs}ms)") }
            .onFailure { Log.w(TAG, "applyBand failed: ${it.message}") }
    }

    /**
     * 由新解速度驱动选档（补令第 3 项交给 PeerLocNative 在 onFix 里调）。
     * 返回本次是否发生了切档（供诊断）。
     */
    fun onSpeedSample(speed: Double?): Boolean {
        val cur = currentBand
        val target = AdaptiveIntervalGate.bandForSpeed(speed ?: 0.0)
        val usable = AdaptiveIntervalGate.hasUsableSpeed(speed)
        if (!usable) {
            return false  // 无速度：保持当前档，迟滞计数不清
        }
        if (target != lastTargetBand) {
            lastTargetBand = target
            consecutiveInTarget = 0
        }
        consecutiveInTarget += 1
        val next = AdaptiveIntervalGate.nextBand(cur, speed, consecutiveInTarget)
        if (next != cur) {
            applyBand(next)
            return true
        }
        return false
    }

    fun stats(): Map<String, Any?> = mapOf(
        "newFixes" to newFixes.get(),
        "callbacks" to callbacks.get(),
        "dropped" to dropped.get(),
        "errors" to errors.get(),
        "running" to (client != null),
        "band" to currentBand.label,
        "intervalMs" to currentBand.intervalMs,
    )

    fun isRunning(): Boolean = client != null

    /**
     * 启动连续定位。成功返回 true；无 Key / 异常返回 false（调用方回退原生链）。
     *
     * [onFix] 只在**新解**时回调，参数已是 GCJ-02 坐标（WGS84 已按现行口径转换）。
     */
    fun start(
        context: Context,
        onFix: (lat: Double, lng: Double, acc: Float, speed: Float, timeMs: Long) -> Unit,
    ): Boolean {
        val ctx = context.applicationContext ?: context
        if (client != null) return true
        val key = readApiKey(ctx)
        if (key.isNullOrBlank()) {
            Log.w(TAG, "no api key -> 回退原生")
            return false
        }
        return try {
            // 隐私合规：与影子链同一调用方式（照搬，不改语义）
            ensurePrivacy(ctx)
            runCatching { AMapLocationClient.setApiKey(key) }
            val c = AMapLocationClient(ctx)
            val opt = AMapLocationClientOption().apply {
                setLocationMode(AMapLocationClientOption.AMapLocationMode.Hight_Accuracy)
                setOnceLocation(false)          // 连续定位（本段核心）
                setOnceLocationLatest(false)    // 不取最近一次缓存结果
                setInterval(INTERVAL_MS)        // 30 s，对齐原生移动节律
                setLocationCacheEnable(false)   // SDK 层关缓存
                setNeedAddress(false)           // 地址走现行 Geocoder 链
                setMockEnable(false)            // 防模拟点
                setHttpTimeOut(8_000L)          // 沿用影子链值
            }
            c.setLocationOption(opt)
            c.setLocationListener { loc: AMapLocation? ->
                callbacks.incrementAndGet()
                if (loc == null) {
                    errors.incrementAndGet()
                    return@setLocationListener
                }
                if (loc.errorCode != 0) {
                    errors.incrementAndGet()
                    Log.w(TAG, "err ${loc.errorCode}: ${loc.errorInfo}")
                    return@setLocationListener
                }
                if (AmapLocGate.shouldDrop(loc.locationType)) {
                    dropped.incrementAndGet()
                    return@setLocationListener
                }
                val (lat, lng) = if (AmapLocGate.needsWgs84Conversion(loc.coordType)) {
                    PeerLocNative.wgs84ToGcj02(loc.latitude, loc.longitude)
                } else {
                    loc.latitude to loc.longitude
                }
                newFixes.incrementAndGet()
                val timeMs = if (loc.time > 0L) loc.time else System.currentTimeMillis()
                val speed = if (loc.speed > 0f) loc.speed else 0f
                onFix(lat, lng, if (loc.accuracy > 0f) loc.accuracy else 9999f, speed, timeMs)
            }
            c.startLocation()
            client = c
            Log.i(TAG, "started: continuous, interval=${INTERVAL_MS}ms")
            true
        } catch (t: Throwable) {
            Log.w(TAG, "start failed: ${t.javaClass.simpleName} ${t.message}")
            runCatching { client?.stopLocation() }
            client = null
            false
        }
    }

    /**
     * 高德隐私合规（自影子评估链（2.9.0 已拆除）**原样迁入**，
     * 影子链拆除后主源与轨迹底图共用；语义一字未改）。
     */
    fun ensurePrivacy(context: Context) {
        val ctx = context.applicationContext ?: context
        try {
            AMapLocationClient.updatePrivacyShow(ctx, true, true)
            AMapLocationClient.updatePrivacyAgree(ctx, true)
        } catch (t: Throwable) {
            Log.w(TAG, "updatePrivacy failed: ${t.message}")
        }
    }

    /**
     * 读 Manifest meta-data 里的高德 Key（自影子评估链（已拆除）的同名实现
     * **原样迁入**，值不写死，仅用于 setApiKey 兜底与诊断打码展示）。
     */
    fun readApiKey(context: Context): String? {
        return try {
            @Suppress("DEPRECATION")
            val info = context.packageManager.getApplicationInfo(
                context.packageName,
                PackageManager.GET_META_DATA,
            )
            info.metaData?.getString("com.amap.api.v2.apikey")?.trim()
        } catch (_: Throwable) {
            null
        }
    }

    fun stop() {
        runCatching { client?.stopLocation() }
        runCatching { client?.onDestroy() }
        client = null
    }

    /** 组装成与原生等价的 Location（provider 固定 amap），供 PeerLocNative 现行管线消费。 */
    fun toLocation(lat: Double, lng: Double, acc: Float, speed: Float, timeMs: Long): Location =
        Location("amap").apply {
            latitude = lat
            longitude = lng
            accuracy = acc
            this.speed = speed
            time = timeMs
        }
}
