package cn.iepose.lovespace.love_space

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.os.Handler
import android.os.Looper
import android.util.LruCache
import android.view.MotionEvent
import android.view.View
import android.view.animation.DecelerateInterpolator
import android.widget.FrameLayout
import com.amap.api.maps.AMap
import com.amap.api.maps.CameraUpdateFactory
import com.amap.api.maps.MapsInitializer
import com.amap.api.maps.TextureMapView
import com.amap.api.maps.model.BitmapDescriptorFactory
import com.amap.api.maps.model.LatLng
import com.amap.api.maps.model.LatLngBounds
import com.amap.api.maps.model.Marker
import com.amap.api.maps.model.MarkerOptions
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.net.HttpURLConnection
import java.net.URL
import java.util.Collections
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs

/**
 * 纯 Kotlin 照片地图标记口径（供 JVM 单测直测）：
 * · 裁定 1：小米相册式仅多图（count > 1）显示角标，单张无角标；
 * · 单点/极近簇防退化：经纬度跨度 < 1e-4 时使用 newLatLngZoom 替代零面积 bounds。
 */
object PhotoMapMarkerLogic {
    fun shouldShowBadge(count: Int): Boolean = count > 1

    fun badgeLabel(count: Int): String = if (count > 99) "99+" else count.toString()

    fun isSinglePointBounds(minLat: Double, maxLat: Double, minLng: Double, maxLng: Double): Boolean =
        abs(maxLat - minLat) < 1e-4 && abs(maxLng - minLng) < 1e-4

    fun lerpCoord(from: Double, to: Double, t: Float): Double =
        from + (to - from) * t.coerceIn(0f, 1f)
}

/**
 * B1 照片地图 PlatformView（合并补令一裁定：小米相册式缩略图标记 + 相机缩放联动）。
 *
 * 独立视图类型 `cn.iepose.lovespace/amap_photo_map_view`，**不改轨迹页既有类**。
 * 坐标约定：服务端已转 GCJ-02（响应带 coord_sys），端上**零二次转换**。
 */
class AmapPhotoMapPlatformView(
    context: Context,
    messenger: BinaryMessenger,
    viewId: Int,
    initialParams: Map<String, Any?>?,
) : PlatformView, MethodChannel.MethodCallHandler {

    private data class ClusterMarkerRef(
        val coverId: String,
        val count: Int,
        val marker: Marker,
    )

    private val container = MapTouchFrameLayout(context)
    private val channel = MethodChannel(messenger, "${AmapPhotoMapConfig.VIEW_TYPE}_$viewId")
    private val disposed = AtomicBoolean(false)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val fetchPool = Executors.newFixedThreadPool(3)
    private val thumbCache = LruCache<String, Bitmap>(48)
    private val inFlight = Collections.synchronizedSet(mutableSetOf<String>())
    private var mapView: TextureMapView? = null
    private var aMap: AMap? = null
    private val tripPins = mutableMapOf<String, Marker>()
    private val markers = mutableListOf<Marker>()
    private val activeRefs = mutableListOf<ClusterMarkerRef>()
    private val clusterIndex = mutableMapOf<String, List<String>>()
    private var clusterAnimator: ValueAnimator? = null
    private var mapLoaded = false
    private var idlePosted = false

    /** 相机空闲防抖 250ms（规格 §3.2）。 */
    private val idleRunnable = Runnable {
        idlePosted = false
        val map = aMap ?: return@Runnable
        if (disposed.get() || !mapLoaded) return@Runnable
        try {
            val b = map.projection?.visibleRegion?.latLngBounds ?: return@Runnable
            val sw = b.southwest ?: return@Runnable
            val ne = b.northeast ?: return@Runnable
            val zoom = map.cameraPosition?.zoom?.toDouble() ?: return@Runnable
            channel.invokeMethod("onCameraIdle", mapOf(
                "minLat" to sw.latitude,
                "maxLat" to ne.latitude,
                "minLng" to sw.longitude,
                "maxLng" to ne.longitude,
                "zoom" to zoom,
            ))
        } catch (_: Throwable) {
            // 销毁竞态或高德投影未就绪时忽略本次空闲回调
        }
    }

    init {
        channel.setMethodCallHandler(this)
        AmapDiagnostics.ensureExceptionLogger()
        try {
            MapsInitializer.updatePrivacyShow(context, true, true)
            MapsInitializer.updatePrivacyAgree(context, true)
            val mv = TextureMapView(context)
            mv.onCreate(null)
            mv.onResume()
            container.addView(
                mv,
                FrameLayout.LayoutParams(
                    FrameLayout.LayoutParams.MATCH_PARENT,
                    FrameLayout.LayoutParams.MATCH_PARENT,
                ),
            )
            mapView = mv
            val map = mv.map
            if (map == null) {
                channel.invokeMethod("onMapError", mapOf(
                    "code" to "init_null_map",
                    "callback" to "AmapPhotoMapPlatformView.init",
                    "message" to "TextureMapView.getMap() returned null",
                ))
            } else {
                aMap = map
                map.uiSettings.apply {
                    isScrollGesturesEnabled = true
                    isZoomGesturesEnabled = true
                    isZoomControlsEnabled = false
                    isCompassEnabled = false
                    isScaleControlsEnabled = false
                }
                map.addOnMapLoadedListener {
                    mapLoaded = true
                    if (!disposed.get() && (markers.isNotEmpty() || tripPins.isNotEmpty())) {
                        scheduleIdle()
                    }
                }
                map.setOnMapTouchListener { ev ->
                    container.parent?.requestDisallowInterceptTouchEvent(
                        ev.actionMasked != MotionEvent.ACTION_UP &&
                            ev.actionMasked != MotionEvent.ACTION_CANCEL,
                    )
                }
                map.setOnCameraChangeListener(object : AMap.OnCameraChangeListener {
                    override fun onCameraChange(position: com.amap.api.maps.model.CameraPosition?) = Unit
                    override fun onCameraChangeFinish(position: com.amap.api.maps.model.CameraPosition?) {
                        if (!disposed.get()) scheduleIdle()
                    }
                })
                if (initialParams != null) applyClusters(initialParams)
                channel.invokeMethod("onMapReady", null)
            }
        } catch (t: Throwable) {
            channel.invokeMethod("onMapError", mapOf(
                "code" to "init_exception",
                "callback" to "AmapPhotoMapPlatformView.init",
                "message" to (t.message ?: "AMap init failed"),
            ))
        }
    }

    private fun scheduleIdle() {
        if (idlePosted) mainHandler.removeCallbacks(idleRunnable)
        idlePosted = true
        mainHandler.postDelayed(idleRunnable, 250L)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "setClusters" -> {
                @Suppress("UNCHECKED_CAST")
                val args = call.arguments as? Map<String, Any?>
                if (args != null) applyClusters(args)
                result.success(true)
            }
            "moveCamera" -> {
                @Suppress("UNCHECKED_CAST")
                val args = call.arguments as? Map<String, Any?>
                val lat = (args?.get("lat") as? Number)?.toDouble()
                val lng = (args?.get("lng") as? Number)?.toDouble()
                val zoom = (args?.get("zoom") as? Number)?.toFloat() ?: 15f
                if (lat != null && lng != null) {
                    aMap?.animateCamera(CameraUpdateFactory.newLatLngZoom(LatLng(lat, lng), zoom))
                    result.success(true)
                } else {
                    result.success(false)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun applyClusters(params: Map<String, Any?>) {
        val map = aMap ?: return
        val headersRaw = params["headers"] as? Map<*, *>
        val headers = buildMap<String, String> {
            headersRaw?.forEach { (k, v) ->
                val ks = k?.toString()?.trim().orEmpty()
                val vs = v?.toString().orEmpty()
                if (ks.isNotEmpty() && vs.isNotEmpty()) put(ks, vs)
            }
        }
        mainHandler.post {
            if (disposed.get()) return@post
            clusterAnimator?.cancel()
            clusterAnimator = null
            // 快照上一轮簇中心，新簇从最近旧簇中心统一平滑展开/聚拢（ui-motion #212）
            val prevPositions = markers.mapNotNull { mk ->
                try {
                    mk.position
                } catch (_: Throwable) {
                    null
                }
            }
            markers.forEach { it.remove() }
            markers.clear()
            activeRefs.clear()
            clusterIndex.clear()

            val animatedMoves = mutableListOf<Triple<Marker, LatLng, LatLng>>()
            val raw = params["clusters"] as? List<*>
            raw?.forEach { entry ->
                val m = entry as? Map<*, *> ?: return@forEach
                val lat = (m["lat"] as? Number)?.toDouble() ?: return@forEach
                val lng = (m["lng"] as? Number)?.toDouble() ?: return@forEach
                val count = (m["count"] as? Number)?.toInt() ?: 1
                val cid = (m["id"] ?: "").toString()
                val ids = (m["photo_ids"] as? List<*>)?.map { it.toString() } ?: emptyList()
                val coverId = (m["cover_id"]?.toString()?.takeIf { it.isNotBlank() })
                    ?: ids.firstOrNull().orEmpty()
                val thumbUrl = (m["thumb_url"] as? String).orEmpty()

                val target = LatLng(lat, lng)
                val origin = prevPositions.minByOrNull { prev ->
                    val dLat = prev.latitude - lat
                    val dLng = prev.longitude - lng
                    dLat * dLat + dLng * dLng
                }?.takeIf { prev ->
                    abs(prev.latitude - lat) < 8.0 && abs(prev.longitude - lng) < 8.0 &&
                        (abs(prev.latitude - lat) > 1e-5 || abs(prev.longitude - lng) > 1e-5)
                } ?: target

                val cached = if (coverId.isNotEmpty()) thumbCache.get(coverId) else null
                val marker = map.addMarker(
                    MarkerOptions()
                        .position(origin)
                        .icon(BitmapDescriptorFactory.fromBitmap(photoPinBitmap(cached, count)))
                        .anchor(0.5f, 0.94f),
                )
                marker?.let {
                    markers.add(it)
                    activeRefs.add(ClusterMarkerRef(coverId, count, it))
                    it.setObject(cid)
                    clusterIndex[cid] = ids
                    if (origin != target) {
                        animatedMoves.add(Triple(it, origin, target))
                    }
                }
                if (cached == null && coverId.isNotEmpty() && thumbUrl.isNotEmpty()) {
                    fetchThumbnail(coverId, thumbUrl, headers)
                }
            }

            if (animatedMoves.isNotEmpty()) {
                clusterAnimator = ValueAnimator.ofFloat(0f, 1f).apply {
                    duration = 360L
                    interpolator = DecelerateInterpolator(2.0f)
                    addUpdateListener { anim ->
                        if (disposed.get() || anim !== clusterAnimator) return@addUpdateListener
                        val t = anim.animatedValue as Float
                        for ((mk, start, end) in animatedMoves) {
                            try {
                                if (!mk.isRemoved) {
                                    mk.position = LatLng(
                                        PhotoMapMarkerLogic.lerpCoord(start.latitude, end.latitude, t),
                                        PhotoMapMarkerLogic.lerpCoord(start.longitude, end.longitude, t),
                                    )
                                }
                            } catch (_: Throwable) {
                            }
                        }
                    }
                    start()
                }
            }

            // Keep visited stops separate from animated photo clusters. The
            // pin sits below its anchor so a photo above it stays tappable.
            val visibleStops = mutableSetOf<String>()
            (params["stops"] as? List<*>)?.forEach { entry ->
                val stop = entry as? Map<*, *> ?: return@forEach
                val id = stop["key"] as? String ?: return@forEach
                val lat = (stop["lat"] as? Number)?.toDouble() ?: return@forEach
                val lng = (stop["lng"] as? Number)?.toDouble() ?: return@forEach
                visibleStops.add(id)
                if (id !in tripPins) {
                    map.addMarker(
                        MarkerOptions().position(LatLng(lat, lng))
                            .icon(BitmapDescriptorFactory.defaultMarker(BitmapDescriptorFactory.HUE_AZURE))
                            .anchor(0.5f, 0f)
                    )?.let {
                        it.setObject(id)
                        tripPins[id] = it
                    }
                }
            }
            for (id in tripPins.keys - visibleStops) tripPins.remove(id)?.remove()

            map.setOnMarkerClickListener { mk ->
                val cid = (mk.`object` as? String) ?: ""
                if (cid in tripPins) {
                    channel.invokeMethod("onStopTap", cid)
                    return@setOnMarkerClickListener true
                }
                val ids = clusterIndex[cid] ?: emptyList()
                channel.invokeMethod("onClusterTap", mapOf(
                    "clusterId" to cid,
                    "photoIds" to ids,
                ))
                true
            }

            val fit = params["fitBounds"] as? Map<*, *>
            if (fit != null) {
                moveToBounds(map, fit)
            }
        }
    }

    private fun fetchThumbnail(coverId: String, thumbUrl: String, headers: Map<String, String>) {
        if (!inFlight.add(coverId) || disposed.get()) return
        fetchPool.execute {
            try {
                val conn = (URL(thumbUrl).openConnection() as HttpURLConnection).apply {
                    connectTimeout = 6_000
                    readTimeout = 6_000
                    instanceFollowRedirects = true
                    headers.forEach { (k, v) -> setRequestProperty(k, v) }
                }
                try {
                    if (conn.responseCode in 200..299) {
                        val decoded = conn.inputStream.use { BitmapFactory.decodeStream(it) }
                        if (decoded != null) {
                            val square = centerCropSquare(decoded, 124)
                            if (square != decoded) decoded.recycle()
                            if (!disposed.get()) {
                                thumbCache.put(coverId, square)
                                mainHandler.post {
                                    if (disposed.get()) return@post
                                    activeRefs.forEach { ref ->
                                        if (ref.coverId == coverId) {
                                            try {
                                                if (!ref.marker.isRemoved) {
                                                    ref.marker.setIcon(
                                                        BitmapDescriptorFactory.fromBitmap(
                                                            photoPinBitmap(square, ref.count),
                                                        ),
                                                    )
                                                }
                                            } catch (_: Throwable) {
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                } finally {
                    conn.disconnect()
                }
            } catch (_: Throwable) {
                // 失败保持中性占位，不抛不卡主线程
            } finally {
                inFlight.remove(coverId)
            }
        }
    }

    private fun centerCropSquare(src: Bitmap, targetPx: Int): Bitmap {
        val side = minOf(src.width, src.height)
        if (side <= 0) return src
        val x = (src.width - side) / 2
        val y = (src.height - side) / 2
        val cropped = Bitmap.createBitmap(src, x, y, side, side)
        if (side == targetPx) return cropped
        val scaled = Bitmap.createScaledBitmap(cropped, targetPx, targetPx, true)
        if (scaled != cropped) cropped.recycle()
        return scaled
    }

    private fun moveToBounds(map: AMap, fit: Map<*, *>) {
        val minLat = (fit["min_lat"] as? Number)?.toDouble() ?: return
        val maxLat = (fit["max_lat"] as? Number)?.toDouble() ?: return
        val minLng = (fit["min_lng"] as? Number)?.toDouble() ?: return
        val maxLng = (fit["max_lng"] as? Number)?.toDouble() ?: return
        if (!minLat.isFinite() || !maxLat.isFinite() || !minLng.isFinite() || !maxLng.isFinite()) return
        if (minLat > maxLat || minLng > maxLng) return
        try {
            if (PhotoMapMarkerLogic.isSinglePointBounds(minLat, maxLat, minLng, maxLng)) {
                map.moveCamera(CameraUpdateFactory.newLatLngZoom(LatLng(minLat, minLng), 15f))
            } else {
                val mv = mapView
                val pad = if (mv != null && mv.width > 0 && mv.height > 0) {
                    minOf(120, mv.width / 4, mv.height / 4)
                } else {
                    48
                }
                val bounds = LatLngBounds(LatLng(minLat, minLng), LatLng(maxLat, maxLng))
                map.moveCamera(CameraUpdateFactory.newLatLngBounds(bounds, pad))
            }
        } catch (_: Throwable) {
            // 地图尚未完成布局时忽略异常，避免崩溃
        }
    }

    /**
     * 小米相册式照片缩略图标记：
     * · 白色圆角相框 + 底部指向尖角 + 阴影；
     * · 主体绘制 .preview.jpg 缩略图（仅未加载/失败时留中性浅灰占位）；
     * · 仅当 count > 1 时右上角叠加玫瑰粉计数角标（单张无角标）。
     */
    private fun photoPinBitmap(thumb: Bitmap?, count: Int): Bitmap {
        val w = 160
        val h = 176
        val bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)

        val cardLeft = 12f
        val cardTop = 18f
        val cardRight = 148f
        val cardBottom = 154f
        val radius = 24f

        // 投影 + 白色相框底部
        val shadowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.argb(46, 0, 0, 0)
        }
        canvas.drawRoundRect(
            RectF(cardLeft, cardTop + 4f, cardRight, cardBottom + 4f),
            radius, radius, shadowPaint,
        )

        val framePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }
        canvas.drawRoundRect(RectF(cardLeft, cardTop, cardRight, cardBottom), radius, radius, framePaint)

        // 底部小白尖角
        val tipPath = Path().apply {
            moveTo(68f, cardBottom - 2f)
            lineTo(92f, cardBottom - 2f)
            lineTo(80f, 168f)
            close()
        }
        canvas.drawPath(tipPath, framePaint)

        // 内层缩略图裁剪区
        val inner = RectF(cardLeft + 6f, cardTop + 6f, cardRight - 6f, cardBottom - 6f)
        val clipPath = Path().apply { addRoundRect(inner, 18f, 18f, Path.Direction.CW) }
        canvas.save()
        canvas.clipPath(clipPath)
        if (thumb != null && !thumb.isRecycled) {
            val imgPaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)
            canvas.drawBitmap(thumb, null, inner, imgPaint)
        } else {
            val phPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#E6E8EE") }
            canvas.drawRect(inner, phPaint)
        }
        canvas.restore()

        // 仅多张簇在右上角绘制计数角标（单张无角标）
        if (PhotoMapMarkerLogic.shouldShowBadge(count)) {
            val label = PhotoMapMarkerLogic.badgeLabel(count)
            val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = Color.WHITE
                textSize = 28f
                typeface = Typeface.DEFAULT_BOLD
                textAlign = Paint.Align.CENTER
            }
            val textW = textPaint.measureText(label)
            val badgeH = 40f
            val badgeW = maxOf(badgeH, textW + 22f)
            val bx2 = 154f
            val bx1 = bx2 - badgeW
            val by1 = 4f
            val by2 = by1 + badgeH
            val badgeRect = RectF(bx1, by1, bx2, by2)

            val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE }
            canvas.drawRoundRect(
                RectF(bx1 - 3f, by1 - 3f, bx2 + 3f, by2 + 3f),
                (badgeH + 6f) / 2f, (badgeH + 6f) / 2f, strokePaint,
            )
            val badgeBg = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.parseColor("#E05A7A") }
            canvas.drawRoundRect(badgeRect, badgeH / 2f, badgeH / 2f, badgeBg)

            val ty = badgeRect.centerY() - (textPaint.descent() + textPaint.ascent()) / 2f
            canvas.drawText(label, badgeRect.centerX(), ty, textPaint)
        }

        return bmp
    }

    override fun getView(): View = container

    override fun dispose() {
        if (!disposed.compareAndSet(false, true)) return
        clusterAnimator?.cancel()
        clusterAnimator = null
        mainHandler.removeCallbacksAndMessages(null)
        channel.setMethodCallHandler(null)
        fetchPool.shutdownNow()
        inFlight.clear()
        thumbCache.evictAll()
        tripPins.clear()
        markers.clear()
        activeRefs.clear()
        clusterIndex.clear()
        mapView?.apply {
            onPause()
            onDestroy()
        }
        mapView = null
        aMap = null
    }
}

/** 照片地图的视图类型与配置（Key 探测复用 AmapConfigChannel.hasApiKey）。 */
object AmapPhotoMapConfig {
    const val VIEW_TYPE = "cn.iepose.lovespace/amap_photo_map_view"
}

class AmapPhotoMapViewFactory(
    private val messenger: BinaryMessenger,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        @Suppress("UNCHECKED_CAST")
        val params = args as? Map<String, Any?>
        return AmapPhotoMapPlatformView(context, messenger, viewId, params)
    }
}
