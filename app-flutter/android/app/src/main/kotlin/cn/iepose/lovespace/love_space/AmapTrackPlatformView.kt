package cn.iepose.lovespace.love_space

import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.view.MotionEvent
import android.view.View
import android.widget.FrameLayout
import java.util.concurrent.atomic.AtomicBoolean
import com.amap.api.maps.AMap
import com.amap.api.maps.CameraUpdateFactory
import com.amap.api.maps.ExceptionLogger
import com.amap.api.maps.MapsInitializer
import com.amap.api.maps.TextureMapView
import com.amap.api.maps.model.BitmapDescriptorFactory
import com.amap.api.maps.model.LatLng
import com.amap.api.maps.model.LatLngBounds
import com.amap.api.maps.model.Marker
import com.amap.api.maps.model.Polyline
import com.amap.api.maps.model.PolylineOptions
import com.amap.api.maps.model.MarkerOptions
import com.amap.api.trace.LBSTraceClient
import com.amap.api.trace.TraceListener
import com.amap.api.trace.TraceLocation
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/**
 * 高德地图加载/鉴权/瓦片下载诊断中心：
 * 通过 `MapsInitializer.setExceptionLogger`、`AMap.OnMapLoadedListener` 与初始化结果
 * 记录错误码并回调当前活跃轨迹视图，绝不允许底图静默全黑；
 * 同时通过 `PeerLocNative.diagnostics` 输出到「采集自检」面板。
 */
object AmapDiagnostics {
    private const val TAG = "AmapDiagnostics"
    private val loggerRegistered = AtomicBoolean(false)

    /** 应用上下文（写原生诊断日志用，由 register 时注入）。 */
    @Volatile
    private var appCtx: android.content.Context? = null

    /**
     * 2.8.8 1B：普通 Key 未开通计费能力时，SDK 在 AuthTask 里无条件抛的三类
     * 提示性异常。本应用只用标准日图 + 折线 + 标记，从不用地形图/GLTF/MVT，
     * 因此就地消化，不让它把整页降级成画布。
     */
    /**
     * 2.8.8 1B 补修（2026-11-30）：白名单必须用**消息原文**匹配。
     *
     * 上一版把 SDK 常量**名**当消息比，而真机抛的是常量**值**（中文
     * 「GLTF功能不支持」），白名单自始至终是死的。
     * 现在直接引用 SDK 常量本身（值由 SDK 定义，杜绝转写漂移）。
     */
    private val toleratedFeatures: List<String> = listOf(
        com.amap.api.maps.AMapException.FEATURE_TERRAIN_NOT_SUPPORT,
        com.amap.api.maps.AMapException.FEATURE_GLTF_NOT_SUPPORT,
        com.amap.api.maps.AMapException.FEATURE_MVT_NOT_SUPPORT,
    )

    /** 抽出来便于 JVM 单测直接注入真实消息原文（不再靠源码字面量自欺）。 */
    fun isToleratedFeatureMessage(message: String?): Boolean {
        if (message.isNullOrEmpty()) return false
        return toleratedFeatures.any { it.isNotEmpty() && message.contains(it) }
    }

    @Volatile
    var toleratedCount: Int = 0
        private set

    @Volatile
    var lastTolerated: String = ""
        private set

    @Volatile
    var status: String = "idle"
        private set

    @Volatile
    var errorCode: String = ""
        private set

    @Volatile
    var errorMessage: String = ""
        private set

    @Volatile
    var errorCallback: String = ""
        private set

    @Volatile
    var errorAtMs: Long = 0L
        private set

    @Volatile
    private var activeErrorSink: ((code: String, callback: String, message: String) -> Unit)? = null

    fun ensureExceptionLogger(context: android.content.Context? = null) {
        context?.applicationContext?.let { appCtx = it }
        if (!loggerRegistered.compareAndSet(false, true)) return
        try {
            MapsInitializer.setExceptionLogger(object : ExceptionLogger {
                override fun onDownloaderException(errCode: Int, responseCode: Int) {
                    val code = "downloader:$errCode/$responseCode"
                    val callback = "ExceptionLogger.onDownloaderException"
                    val msg = "AMap downloader failed (errorCode=$errCode, responseCode=$responseCode)"
                    android.util.Log.w(TAG, "$callback -> $msg")
                    recordError(code, callback, msg)
                }

                override fun onException(t: Throwable?) {
                    val type = t?.javaClass?.simpleName ?: "Throwable"
                    val code = "sdk:$type"
                    val callback = "ExceptionLogger.onException"
                    val msg = t?.message ?: "AMap SDK exception ($type)"
                    // 2.8.8 1B：三类「未开通计费能力」的提示性异常就地消化——
                    // 只记 logcat + 诊断信息级，不 recordError、不 emit 到 Dart，
                    // 真地图继续用（此前一律当致命 → 整页降级画布 + 自检行假红）。
                    if (isToleratedFeatureMessage(msg)) {
                        toleratedCount += 1
                        lastTolerated = msg
                        android.util.Log.i(TAG, "tolerated (feature not used): $msg")
                        writeNativeDiag("tolerated", callback, msg, t)
                        return
                    }
                    // 其余仍走致命路径；同时把「完整消息 + 堆栈」写进原生诊断日志
                    android.util.Log.w(TAG, "$callback -> $msg", t)
                    writeNativeDiag("fatal", callback, msg, t)
                    recordError(code, callback, msg)
                }
            })
        } catch (t: Throwable) {
            android.util.Log.w(TAG, "setExceptionLogger failed", t)
        }
    }

    fun attachSink(sink: (code: String, callback: String, message: String) -> Unit) {
        activeErrorSink = sink
    }

    fun detachSink(sink: (code: String, callback: String, message: String) -> Unit) {
        if (activeErrorSink === sink) {
            activeErrorSink = null
        }
    }

    fun recordLoaded() {
        status = "loaded"
        errorCode = ""
        errorMessage = ""
        errorCallback = ""
    }

    fun recordError(code: String, callback: String, message: String) {
        status = "error"
        errorCode = code
        errorCallback = callback
        errorMessage = message
        errorAtMs = System.currentTimeMillis()
        activeErrorSink?.invoke(code, callback, message)
    }

    /**
     * 原生诊断日志（`peer-loc/map-diag.log`）：完整消息 + 堆栈，不再只进 logcat
     * （logcat 会被截断/滚动丢失，真机事后无从追溯）。
     */
    private fun writeNativeDiag(kind: String, callback: String, message: String, t: Throwable?) {
        val ctx = appCtx ?: return
        try {
            val dir = java.io.File(ctx.getExternalFilesDir(null), "peer-loc")
            if (!dir.exists()) dir.mkdirs()
            val sb = StringBuilder()
            sb.append('[').append(System.currentTimeMillis()).append("] ")
                .append(kind).append(' ').append(callback).append(" -> ").append(message).append('\n')
            if (t != null) {
                sb.append(t.stackTraceToString()).append('\n')
            }
            java.io.File(dir, "map-diag.log").appendText(sb.toString())
        } catch (_: Throwable) {
        }
    }

    fun snapshot(): Map<String, Any?> = mapOf(
        "status" to status,
        "errorCode" to errorCode,
        "errorMessage" to errorMessage,
        "callback" to errorCallback,
        "errorAt" to errorAtMs,
        "toleratedCount" to toleratedCount,
        "lastTolerated" to lastTolerated,
    )
}

/**
 * 阻止外层竖向滚动列表（Flutter / Android 父容器）在触摸事件按下与滑动过程中抢走地图手势。
 */
// 2.9.2：照片地图 PlatformView 复用同一触摸容器（只放开可见性，行为零改动）。
internal class MapTouchFrameLayout(context: Context) : FrameLayout(context) {
    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        when (ev.actionMasked) {
            MotionEvent.ACTION_DOWN,
            MotionEvent.ACTION_MOVE,
            MotionEvent.ACTION_POINTER_DOWN -> parent?.requestDisallowInterceptTouchEvent(true)
            MotionEvent.ACTION_UP,
            MotionEvent.ACTION_CANCEL -> parent?.requestDisallowInterceptTouchEvent(false)
        }
        return super.dispatchTouchEvent(ev)
    }
}

/**
 * 主线程预加载高德 3D SDK 与底层 JNI 动态库：
 * - 合规要求：updatePrivacyShow / updatePrivacyAgree 必须最先调用；
 * - 治本逻辑：在 MainActivity.onCreate（主线程、带完整应用 ClassLoader）调用
 *   MapsInitializer.initialize + System.loadLibrary("AMapSDK_MAP_v9_8_3")，
 *   确保 JNI_OnLoad 的 FindClass/GetStaticMethodID 在应用类加载器上下文执行，
 *   杜绝首次在 GL 渲染线程加载 .so 时找不到 SDK Java 类而触发 SIGABRT。
 */
object AmapPreload {
    private const val TAG = "AmapPreload"

    @Volatile
    private var initialized = false

    fun initOnMainThread(context: Context) {
        if (initialized) return
        initialized = true
        try {
            val appCtx = context.applicationContext
            MapsInitializer.updatePrivacyShow(appCtx, true, true)
            MapsInitializer.updatePrivacyAgree(appCtx, true)
            AmapLocSource.ensurePrivacy(appCtx)
            AmapDiagnostics.ensureExceptionLogger(appCtx)
            MapsInitializer.initialize(appCtx)
            System.loadLibrary("AMapSDK_MAP_v9_8_3")
            android.util.Log.i(
                TAG,
                "AMapSDK_MAP_v9_8_3 loaded on thread=${Thread.currentThread().name}"
            )
        } catch (t: Throwable) {
            android.util.Log.w(
                TAG,
                "preload failed on thread=${Thread.currentThread().name}",
                t
            )
        }
    }
}

/**
 * 高德地图配置通道：向 Flutter 汇报是否已注入有效 AMAP_API_KEY。
 * Key 为空时 Flutter 自动走自绘轨迹画布回退，不白屏。
 */
object AmapConfigChannel {
    const val CHANNEL_NAME = "cn.iepose.lovespace/amap_config"
    const val VIEW_TYPE = "cn.iepose.lovespace/amap_track_view"

    fun register(messenger: BinaryMessenger, context: Context) {
        MethodChannel(messenger, CHANNEL_NAME).setMethodCallHandler { call, result ->
            when (call.method) {
                "hasApiKey" -> {
                    val key = readApiKey(context)
                    result.success(!key.isNullOrBlank())
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun readApiKey(context: Context): String? {
        return try {
            @Suppress("DEPRECATION")
            val info = context.packageManager.getApplicationInfo(
                context.packageName,
                PackageManager.GET_META_DATA
            )
            info.metaData?.getString("com.amap.api.v2.apikey")?.trim()
        } catch (_: Throwable) {
            null
        }
    }
}

class AmapTrackViewFactory(
    private val messenger: BinaryMessenger
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        @Suppress("UNCHECKED_CAST")
        val params = args as? Map<String, Any?>
        return AmapTrackPlatformView(context, messenger, viewId, params)
    }
}

/**
 * C2 足迹点位页高德 3D 地图 PlatformView（使用 TextureMapView 避免 SurfaceView 裁切/遮挡问题）。
 *
 * 能力清单：
 * - 初始化前强制执行高德隐私合规声明（updatePrivacyShow + updatePrivacyAgree）；
 * - 支持双指缩放、拖拽；手动拖拽触发 onUserDrag 进入自由浏览模式；
 * - 按当日足迹自动缩放适配边界（recenter 一键回到全部足迹）；
 * - 稀疏足迹点位 + 停留点可点气泡（已退役连续折线与逐秒回放光点）；
 * - 任何初始化异常通过 onMapError 通知 Flutter 自动回退自绘画布。
 */
class AmapTrackPlatformView(
    context: Context,
    messenger: BinaryMessenger,
    viewId: Int,
    initialParams: Map<String, Any?>?
) : PlatformView, MethodChannel.MethodCallHandler {

    private val container = MapTouchFrameLayout(context)
    private val channel = MethodChannel(messenger, "${AmapConfigChannel.VIEW_TYPE}_$viewId")
    private val disposed = AtomicBoolean(false)
    private val errorReported = AtomicBoolean(false)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var mapView: TextureMapView? = null
    private var aMap: AMap? = null
    private var lastBounds: LatLngBounds? = null
    private var lastSinglePoint: LatLng? = null
    private var mapLoaded = false
    private var mapLoadedListener: AMap.OnMapLoadedListener? = null
    private val errorSink: (String, String, String) -> Unit = { code, callback, message ->
        mainHandler.post { emitMapError(code, callback, message) }
    }
    private val loadTimeoutRunnable = Runnable {
        if (!disposed.get() && !mapLoaded) {
            AmapDiagnostics.recordError(
                "load_timeout:8000ms",
                "AMap.OnMapLoadedListener(timeout)",
                "AMap tiles/map did not load within 8s"
            )
        }
    }

    init {
        channel.setMethodCallHandler(this)
        AmapDiagnostics.ensureExceptionLogger()
        AmapDiagnostics.attachSink(errorSink)
        try {
            // 高德 SDK 合规要求：创建地图前必须先声明隐私合规并同意
            MapsInitializer.updatePrivacyShow(context, true, true)
            MapsInitializer.updatePrivacyAgree(context, true)

            val mv = TextureMapView(context)
            mv.onCreate(null)
            mv.onResume()
            container.addView(
                mv,
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.MATCH_PARENT
                )
            )
            mapView = mv
            val map = mv.map
            if (map == null) {
                AmapDiagnostics.recordError(
                    "init_null_map",
                    "AmapTrackPlatformView.init",
                    "TextureMapView.getMap() returned null"
                )
            } else {
                aMap = map
                map.uiSettings.apply {
                    isScrollGesturesEnabled = true
                    isZoomGesturesEnabled = true
                    isZoomControlsEnabled = false
                    isCompassEnabled = false
                    isScaleControlsEnabled = true
                }
                val loaded = AMap.OnMapLoadedListener {
                    if (disposed.get()) return@OnMapLoadedListener
                    mapLoaded = true
                    mainHandler.removeCallbacks(loadTimeoutRunnable)
                    AmapDiagnostics.recordLoaded()
                    recenterCamera(map)
                }
                mapLoadedListener = loaded
                map.addOnMapLoadedListener(loaded)
                mainHandler.postDelayed(loadTimeoutRunnable, 8_000L)

                map.setOnMapTouchListener { ev ->
                    container.parent?.requestDisallowInterceptTouchEvent(
                        ev.actionMasked != MotionEvent.ACTION_UP &&
                            ev.actionMasked != MotionEvent.ACTION_CANCEL
                    )
                    if (!disposed.get() && ev.action == MotionEvent.ACTION_MOVE) {
                        channel.invokeMethod("onUserDrag", null)
                    }
                }
                if (initialParams != null) {
                    applyTrackData(map, initialParams)
                }
                if (!disposed.get()) {
                    channel.invokeMethod("onMapReady", null)
                }
            }
        } catch (t: Throwable) {
            AmapDiagnostics.recordError(
                "init_exception",
                "AmapTrackPlatformView.init",
                t.message ?: "AMap init failed"
            )
        }
    }

    private fun emitMapError(code: String, callback: String, message: String) {
        if (disposed.get() || !errorReported.compareAndSet(false, true)) return
        mainHandler.removeCallbacks(loadTimeoutRunnable)
        channel.invokeMethod(
            "onMapError",
            mapOf(
                "code" to code,
                "callback" to callback,
                "message" to message,
            )
        )
    }

    override fun getView(): View = container

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (disposed.get()) {
            result.success(false)
            return
        }
        val map = aMap
        if (map == null) {
            result.success(false)
            return
        }
        when (call.method) {
            "setTrackData" -> {
                @Suppress("UNCHECKED_CAST")
                val args = call.arguments as? Map<String, Any?>
                if (args != null) {
                    applyTrackData(map, args)
                }
                result.success(true)
            }
            "setReplayPosition" -> {
                val args = call.arguments as? Map<*, *>
                val lat = (args?.get("lat") as? Number)?.toDouble()
                val lng = (args?.get("lng") as? Number)?.toDouble()
                if (lat == null || lng == null) {
                    replayMarker?.remove()
                    replayMarker = null
                } else {
                    val position = LatLng(lat, lng)
                    val marker = replayMarker
                    if (marker == null) {
                        replayMarker = map.addMarker(
                            MarkerOptions().position(position).anchor(0.5f, 0.5f)
                                .icon(BitmapDescriptorFactory.defaultMarker(BitmapDescriptorFactory.HUE_AZURE))
                        )
                    } else {
                        marker.position = position
                    }
                }
                result.success(true)
            }
            "focusPoint" -> {
                @Suppress("UNCHECKED_CAST")
                val args = call.arguments as? Map<String, Any?>
                val lat = (args?.get("lat") as? Number)?.toDouble()
                val lng = (args?.get("lng") as? Number)?.toDouble()
                if (lat != null && lng != null) {
                    map.animateCamera(CameraUpdateFactory.newLatLngZoom(LatLng(lat, lng), 16f))
                }
                result.success(true)
            }
            "recenter" -> {
                recenterCamera(map)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private var replayMarker: Marker? = null
    private var traceSessionSeq: Int = 0

    private fun applyTrackData(map: AMap, data: Map<String, Any?>) {
        map.clear()
        replayMarker = null
        lastBounds = null
        lastSinglePoint = null
        val sessionSeq = ++traceSessionSeq

        val isStreet = data["isStreet"] == true
        val alreadySnapped = data["snapped"] == true
        // 地图可读性优先于跟随主题：高德 3D 夜间样式底图极暗，深浅双模式统一采用标准日图。
        map.mapType = AMap.MAP_TYPE_NORMAL

        val boundsBuilder = LatLngBounds.Builder()
        var coordCount = 0
        var firstCoord: LatLng? = null

        fun recordCoord(ll: LatLng) {
            boundsBuilder.include(ll)
            if (firstCoord == null) firstCoord = ll
            if (ll.latitude < Double.POSITIVE_INFINITY) {
                coordCount++
            }
        }

        var minLat = Double.POSITIVE_INFINITY
        var maxLat = Double.NEGATIVE_INFINITY
        var minLng = Double.POSITIVE_INFINITY
        var maxLng = Double.NEGATIVE_INFINITY
        fun trackBound(ll: LatLng) {
            recordCoord(ll)
            if (ll.latitude < minLat) minLat = ll.latitude
            if (ll.latitude > maxLat) maxLat = ll.latitude
            if (ll.longitude < minLng) minLng = ll.longitude
            if (ll.longitude > maxLng) maxLng = ll.longitude
        }

        if (!isStreet) {
            val lines = data["lines"] as? List<*> ?: emptyList<Any>()
            val snappedDistances = HashMap<Int, Double>()
            val rawLineDistances = HashMap<Int, Double>()
            for ((lineIdx, entry) in lines.withIndex()) {
                val line = entry as? Map<*, *> ?: continue
                val points = line["points"] as? List<*> ?: continue
                val color = (line["color"] as? Number)?.toInt() ?: continue
                val coords = ArrayList<LatLng>()
                val traceLocs = ArrayList<TraceLocation>()
                for (raw in points) {
                    val point = raw as? Map<*, *> ?: continue
                    val lat = (point["lat"] as? Number)?.toDouble() ?: continue
                    val lng = (point["lng"] as? Number)?.toDouble() ?: continue
                    val tsSec = (point["ts"] as? Number)?.toDouble() ?: 0.0
                    val speedMps = (point["speed"] as? Number)?.toDouble() ?: 0.0
                    coords.add(LatLng(lat, lng))
                    if (tsSec > 0.0) {
                        traceLocs.add(
                            TraceLocation(
                                lat,
                                lng,
                                (speedMps * 3.6).toFloat().coerceAtLeast(0f),
                                0f,
                                (tsSec * 1000.0).toLong(),
                            )
                        )
                    }
                }
                val dashed = line["dashed"] == true
                if (coords.size < 2) continue
                coords.forEach(::trackBound)
                val opts = PolylineOptions()
                    .addAll(coords)
                    .color(color)
                    .width(if (dashed) 7f else 9f)
                if (dashed) {
                    opts.setDottedLine(true)
                        .setDottedLineType(PolylineOptions.DOTTEDLINE_TYPE_CIRCLE)
                }
                val drawnPoly: Polyline? = map.addPolyline(opts)
                rawLineDistances[lineIdx] = polylineMeters(coords)

                // 后端未贴合道路时，端侧调用高德 LBSTraceClient 自动贴合道路并重算路程。
                if (!alreadySnapped && traceLocs.size >= 2) {
                    try {
                        val client = LBSTraceClient.getInstance(container.context.applicationContext)
                        client.queryProcessedTrace(
                            sessionSeq * 1000 + lineIdx,
                            traceLocs,
                            LBSTraceClient.TYPE_AMAP,
                            object : TraceListener {
                                override fun onRequestFailed(lineID: Int, errorInfo: String?) {}
                                override fun onTraceProcessing(
                                    lineID: Int,
                                    index: Int,
                                    segments: MutableList<LatLng>?,
                                ) {}

                                override fun onFinished(
                                    lineID: Int,
                                    linepoints: MutableList<LatLng>?,
                                    distance: Int,
                                    waitingtime: Int,
                                ) {
                                    if (disposed.get() || sessionSeq != traceSessionSeq) return
                                    if (linepoints == null || linepoints.size < 2 || distance <= 0) return
                                    mainHandler.post {
                                        if (disposed.get() || sessionSeq != traceSessionSeq) return@post
                                        try {
                                            drawnPoly?.apply {
                                                setPoints(linepoints)
                                                setDottedLine(false)
                                                width = 9f
                                            }
                                            snappedDistances[lineIdx] = distance.toDouble()
                                            var totalDist = 0.0
                                            for ((idx, rawD) in rawLineDistances) {
                                                totalDist += snappedDistances[idx] ?: rawD
                                            }
                                            if (totalDist > 0.0) {
                                                channel.invokeMethod(
                                                    "onTrackSnapped",
                                                    mapOf("distanceM" to totalDist),
                                                )
                                            }
                                        } catch (_: Throwable) {
                                        }
                                    }
                                }
                            },
                        )
                    } catch (_: Throwable) {
                        // 离线或 SDK 未启用轨迹纠偏时保留原折线，不报错
                    }
                }
            }
        }
        @Suppress("UNCHECKED_CAST")
        val rawMarkers = (data["markers"] as? List<Map<String, Any?>>)
            ?: (data["points"] as? List<Map<String, Any?>>)
            ?: emptyList()
        for ((idx, pt) in rawMarkers.withIndex()) {
            val lat = (pt["lat"] as? Number)?.toDouble() ?: continue
            val lng = (pt["lng"] as? Number)?.toDouble() ?: continue
            val title = (pt["title"] as? String)?.takeIf { it.isNotBlank() } ?: "足迹 #${idx + 1}"
            val snippet = (pt["snippet"] as? String) ?: ""
            val isLatest = pt["isLatest"] == true
            val ll = LatLng(lat, lng)
            map.addMarker(
                MarkerOptions()
                    .position(ll)
                    .title(title)
                    .snippet(snippet)
                    .icon(BitmapDescriptorFactory.defaultMarker(
                        when {
                            isStreet -> BitmapDescriptorFactory.HUE_AZURE
                            isLatest -> BitmapDescriptorFactory.HUE_ROSE
                            else -> BitmapDescriptorFactory.HUE_ORANGE
                        }
                    ))
            )
            trackBound(ll)
        }

        @Suppress("UNCHECKED_CAST")
        val rawStays = (data["stays"] as? List<Map<String, Any?>>) ?: emptyList()
        for (st in rawStays) {
            val lat = (st["lat"] as? Number)?.toDouble() ?: continue
            val lng = (st["lng"] as? Number)?.toDouble() ?: continue
            val title = (st["title"] as? String) ?: "停留点"
            val snippet = (st["snippet"] as? String) ?: ""
            val ll = LatLng(lat, lng)
            map.addMarker(
                MarkerOptions()
                    .position(ll)
                    .title(title)
                    .snippet(snippet)
                    .icon(BitmapDescriptorFactory.defaultMarker(BitmapDescriptorFactory.HUE_AZURE))
            )
            trackBound(ll)
        }

        val hasSpan = coordCount >= 2 &&
            ((maxLat - minLat) >= 1e-5 || (maxLng - minLng) >= 1e-5)
        if (hasSpan) {
            lastBounds = try {
                boundsBuilder.build()
            } catch (_: Throwable) {
                null
            }
        }
        lastSinglePoint = firstCoord
        recenterCamera(map)
    }

    private fun polylineMeters(coords: List<LatLng>): Double {
        if (coords.size < 2) return 0.0
        var sum = 0.0
        val out = FloatArray(1)
        for (i in 0 until coords.size - 1) {
            android.location.Location.distanceBetween(
                coords[i].latitude,
                coords[i].longitude,
                coords[i + 1].latitude,
                coords[i + 1].longitude,
                out,
            )
            if (out[0].isFinite() && out[0] > 0f) {
                sum += out[0].toDouble()
            }
        }
        return sum
    }

    private fun recenterCamera(map: AMap) {
        try {
            val bounds = lastBounds
            if (bounds != null) {
                val mv = mapView
                val pad = if (mv != null && mv.width > 0 && mv.height > 0) {
                    minOf(88, mv.width / 4, mv.height / 4)
                } else {
                    48
                }
                map.animateCamera(CameraUpdateFactory.newLatLngBounds(bounds, pad))
            } else {
                val single = lastSinglePoint
                if (single != null) {
                    map.animateCamera(CameraUpdateFactory.newLatLngZoom(single, 15f))
                }
            }
        } catch (_: Throwable) {
            // 地图尚未完成布局时延迟到 onMapLoaded 再居中，避免异常阻断初始化
        }
    }

    override fun dispose() {
        if (!disposed.compareAndSet(false, true)) return
        AmapDiagnostics.detachSink(errorSink)
        mainHandler.removeCallbacks(loadTimeoutRunnable)
        channel.setMethodCallHandler(null)
        val teardown = Runnable {
            val mv = mapView
            val map = aMap
            val loaded = mapLoadedListener
            mapView = null
            aMap = null
            mapLoadedListener = null
            lastBounds = null
            lastSinglePoint = null

            try {
                if (loaded != null) {
                    map?.removeOnMapLoadedListener(loaded)
                }
                map?.setOnMapTouchListener(null)
                map?.stopAnimation()
                map?.clear()
            } catch (_: Throwable) {
                // ignore map cleanup errors before view teardown
            }

            if (mv != null) {
                // 按 TextureMapView 官方生命周期顺序：先暂停 GL 渲染，再从父容器摘除
                // 完成 Surface 分离，最后仅执行一次 onDestroy() 释放引擎。
                try {
                    mv.onPause()
                } catch (_: Throwable) {}
                try {
                    container.removeView(mv)
                } catch (_: Throwable) {}
                try {
                    mv.onDestroy()
                } catch (_: Throwable) {}
            }
        }
        if (Looper.myLooper() == Looper.getMainLooper()) {
            teardown.run()
        } else {
            mainHandler.post(teardown)
        }
    }
}
