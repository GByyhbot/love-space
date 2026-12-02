package cn.iepose.lovespace.love_space

import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.amap.api.location.AMapLocation
import com.amap.api.location.AMapLocationClient
import com.amap.api.location.AMapLocationClientOption
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * C2 定位改点位采样 · 高德/原生复用解护栏与坐标系分支。
 */
internal object AmapLocGate {
    const val TYPE_SAME_REQ = 2
    const val TYPE_FIX_CACHE = 4
    const val TYPE_LAST_CACHE = 9

    /** 复用解名单：2=same_req、4=fix_cache、9=last_cache 一律丢弃。 */
    fun shouldDrop(locationType: Int): Boolean =
        locationType == TYPE_SAME_REQ ||
            locationType == TYPE_FIX_CACHE ||
            locationType == TYPE_LAST_CACHE

    /** 坐标系分支：只有 WGS84 需要转 GCJ-02，GCJ-02 直用（二次转换会整体偏移）。 */
    fun needsWgs84Conversion(coordType: String?): Boolean =
        (coordType ?: "").uppercase(Locale.ROOT) == AMapLocation.COORD_TYPE_WGS84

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
 * C2 单次按需取点器（`OnceFixRequester` 口径）：
 *
 * 1. 关闭连续后台长驻循环；每次唤醒开启最长 25s 微窗 (`WINDOW_MS`)；
 * 2. 首选高德 (`setLocationCacheEnable(false)`, 过滤 2/4/9 复用解)；
 * 3. 若 12s 内未获高德候选或高德不可用/鉴权失败，立即并联原生 `LocationManager`
 *    (`NETWORK_PROVIDER` + `GPS_PROVIDER`) 抢采至 25s 上限；
 * 4. 收到 `acc <= 25m` 立即采纳并关闭全部定位引擎 (`stopLocation` + `onDestroy` / `removeUpdates`)；
 *    否则满 25s 选窗内 `acc` 最小有效点 (`acc <= 150m`)，0 有效点如实回报失败原因。
 */
object AmapLocSource {
    private const val TAG = "AmapLocSource"
    const val WINDOW_MS: Long = LocationDebounceConfig.SAMPLE_WINDOW_MS
    const val NATIVE_FALLBACK_AT_MS: Long = LocationDebounceConfig.NATIVE_FALLBACK_AT_MS

    data class FixOutcome(
        val fix: RawFix?,
        val provider: String,
        val errorReason: String?,
    )

    private val mainHandler: Handler by lazy { Handler(Looper.getMainLooper()) }
    private val newFixes = AtomicInteger(0)
    private val dropped = AtomicInteger(0)
    private val errors = AtomicInteger(0)
    private val callbacks = AtomicInteger(0)

    @Volatile
    private var activeCancel: (() -> Unit)? = null

    fun isSampling(): Boolean = activeCancel != null
    fun isRunning(): Boolean = isSampling()

    fun stats(): Map<String, Any?> = mapOf(
        "newFixes" to newFixes.get(),
        "callbacks" to callbacks.get(),
        "dropped" to dropped.get(),
        "errors" to errors.get(),
        "running" to isSampling(),
    )

    fun cancel() {
        val fn = activeCancel ?: return
        val runCancel = {
            fn.invoke()
            activeCancel = null
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            runCancel()
        } else {
            mainHandler.post(runCancel)
        }
    }

    /**
     * 执行一次最长 25s 的单点收敛取点；无论成功、超时还是异常都会释放全部句柄。
     */
    fun requestSingleFix(
        context: Context,
        preferredSource: String = PeerLocNative.SOURCE_AMAP,
        onDone: (FixOutcome) -> Unit,
    ): Boolean {
        val ctx = context.applicationContext ?: context
        if (Looper.myLooper() != Looper.getMainLooper()) {
            mainHandler.post { requestSingleFix(ctx, preferredSource, onDone) }
            return true
        }
        if (activeCancel != null) {
            Log.d(TAG, "single-fix skipped: session already active")
            return false
        }

        val finished = AtomicBoolean(false)
        val candidates = mutableListOf<Pair<RawFix, String>>()
        var lastErrReason: String? = null
        var amapClient: AMapLocationClient? = null
        var lm: LocationManager? = null
        var nativeListener: LocationListener? = null
        var fallbackRunnable: Runnable? = null
        var timeoutRunnable: Runnable? = null

        fun cleanup() {
            fallbackRunnable?.let { mainHandler.removeCallbacks(it) }
            timeoutRunnable?.let { mainHandler.removeCallbacks(it) }
            runCatching { amapClient?.stopLocation() }
            runCatching { amapClient?.onDestroy() }
            amapClient = null
            nativeListener?.let { l -> runCatching { lm?.removeUpdates(l) } }
            nativeListener = null
            lm = null
            activeCancel = null
        }

        fun finish(outcome: FixOutcome) {
            if (!finished.compareAndSet(false, true)) return
            cleanup()
            onDone(outcome)
        }

        fun acceptCandidate(fix: RawFix, src: String) {
            if (finished.get()) return
            if (!LocationUtils.isValidAccuracy(fix.acc)) {
                Log.d(TAG, "candidate ignored acc=${fix.acc}m src=$src")
                return
            }
            candidates.add(fix to src)
            newFixes.incrementAndGet()
            if (PointSamplingGate.shouldEarlyExit(fix.acc)) {
                Log.i(TAG, "early-exit fix acc=${fix.acc}m src=$src")
                finish(FixOutcome(fix = fix, provider = src, errorReason = null))
            }
        }

        fun startNativeFallback() {
            if (finished.get() || nativeListener != null) return
            try {
                val manager = ctx.getSystemService(Context.LOCATION_SERVICE) as? LocationManager ?: return
                lm = manager
                val l = LocationListener { loc ->
                    callbacks.incrementAndGet()
                    val (lat, lng) = PeerLocNative.wgs84ToGcj02(loc.latitude, loc.longitude)
                    val timeMs = if (loc.time > 0L) loc.time else System.currentTimeMillis()
                    val acc = if (loc.accuracy > 0f) loc.accuracy.toDouble() else 9999.0
                    val spd = if (loc.speed > 0f) loc.speed.toDouble() else 0.0
                    acceptCandidate(RawFix(lat, lng, acc, spd, timeMs), PeerLocNative.SOURCE_NATIVE)
                }
                nativeListener = l
                runCatching {
                    manager.requestLocationUpdates(
                        LocationManager.NETWORK_PROVIDER, 1_500L, 0f, l, Looper.getMainLooper())
                }
                runCatching {
                    manager.requestLocationUpdates(
                        LocationManager.GPS_PROVIDER, 1_500L, 0f, l, Looper.getMainLooper())
                }
                Log.i(TAG, "native fallback started")
            } catch (t: Throwable) {
                lastErrReason = "native_start_${t.javaClass.simpleName}"
                Log.w(TAG, "native fallback failed: ${t.message}")
            }
        }

        activeCancel = {
            if (finished.compareAndSet(false, true)) {
                cleanup()
            }
        }

        timeoutRunnable = Runnable {
            val best = PointSamplingGate.pickBestCandidate(candidates.map { it.first })
            if (best != null) {
                val bestPair = candidates.firstOrNull { it.first == best }
                val src = bestPair?.second ?: preferredSource
                Log.i(TAG, "window best fix acc=${best.acc}m src=$src (${candidates.size} candidates)")
                finish(FixOutcome(fix = best, provider = src, errorReason = null))
            } else {
                val reason = lastErrReason ?: "timeout_no_fix"
                Log.w(TAG, "window expired with 0 valid fixes: $reason")
                finish(FixOutcome(fix = null, provider = preferredSource, errorReason = reason))
            }
        }
        mainHandler.postDelayed(timeoutRunnable, WINDOW_MS)

        var amapStarted = false
        if (preferredSource == PeerLocNative.SOURCE_AMAP) {
            val key = readApiKey(ctx)
            if (!key.isNullOrBlank()) {
                try {
                    ensurePrivacy(ctx)
                    runCatching { AMapLocationClient.setApiKey(key) }
                    val c = AMapLocationClient(ctx)
                    val opt = AMapLocationClientOption().apply {
                        setLocationMode(AMapLocationClientOption.AMapLocationMode.Hight_Accuracy)
                        setOnceLocation(false)
                        setOnceLocationLatest(false)
                        setInterval(2_000L)
                        setLocationCacheEnable(false)
                        setNeedAddress(false)
                        setMockEnable(false)
                        setHttpTimeOut(8_000L)
                    }
                    c.setLocationOption(opt)
                    c.setLocationListener { loc: AMapLocation? ->
                        if (finished.get()) return@setLocationListener
                        callbacks.incrementAndGet()
                        if (loc == null) {
                            errors.incrementAndGet()
                            lastErrReason = "amap_null"
                            return@setLocationListener
                        }
                        if (loc.errorCode != 0) {
                            errors.incrementAndGet()
                            lastErrReason = "amap_err_${loc.errorCode}"
                            Log.w(TAG, "amap err ${loc.errorCode}: ${loc.errorInfo}")
                            startNativeFallback()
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
                        val timeMs = if (loc.time > 0L) loc.time else System.currentTimeMillis()
                        val acc = if (loc.accuracy > 0f) loc.accuracy.toDouble() else 9999.0
                        val spd = if (loc.speed > 0f) loc.speed.toDouble() else 0.0
                        acceptCandidate(RawFix(lat, lng, acc, spd, timeMs), PeerLocNative.SOURCE_AMAP)
                    }
                    c.startLocation()
                    amapClient = c
                    amapStarted = true
                } catch (t: Throwable) {
                    lastErrReason = "amap_init_${t.javaClass.simpleName}"
                    Log.w(TAG, "amap init failed: ${t.message}")
                    runCatching { amapClient?.onDestroy() }
                    amapClient = null
                }
            } else {
                lastErrReason = "amap_no_key"
            }
        }

        if (!amapStarted) {
            startNativeFallback()
        } else {
            val fb = Runnable {
                if (!finished.get() && candidates.isEmpty()) {
                    startNativeFallback()
                }
            }
            fallbackRunnable = fb
            mainHandler.postDelayed(fb, NATIVE_FALLBACK_AT_MS)
        }
        return true
    }

    fun ensurePrivacy(context: Context) {
        val ctx = context.applicationContext ?: context
        try {
            AMapLocationClient.updatePrivacyShow(ctx, true, true)
            AMapLocationClient.updatePrivacyAgree(ctx, true)
        } catch (t: Throwable) {
            Log.w(TAG, "updatePrivacy failed: ${t.message}")
        }
    }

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
        cancel()
    }

    fun toLocation(lat: Double, lng: Double, acc: Float, speed: Float, timeMs: Long): Location =
        Location("amap").apply {
            latitude = lat
            longitude = lng
            accuracy = acc
            this.speed = speed
            time = timeMs
        }
}
