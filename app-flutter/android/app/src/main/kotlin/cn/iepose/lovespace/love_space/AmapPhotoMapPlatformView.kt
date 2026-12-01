package cn.iepose.lovespace.love_space

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Typeface
import android.os.Handler
import android.os.Looper
import android.view.MotionEvent
import android.view.View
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
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 2.9.2 照片地图 PlatformView（规格 §3.2）。
 *
 * 独立视图类型 `cn.iepose.lovespace/amap_photo_map_view`，**不改轨迹页既有类**
 * （只复用了它的 AmapPreload / AmapConfigChannel / AmapDiagnostics / 触摸容器）。
 *
 * 能力：
 * · `setClusters(clusters, fitBounds)` —— 画数量徽标气泡 Marker；
 * · 相机空闲 `onCameraIdle{minLat,maxLat,minLng,maxLng,zoom}`（防抖 250ms）；
 * · 点簇 `onClusterTap{clusterId, photoIds}`；
 * · 无 Key / 致命异常 → `onMapError`，Flutter 侧显示友好提示态，不白屏。
 *
 * 坐标约定：服务端已转 GCJ-02（响应带 coord_sys），端上**零二次转换**——
 * 直接把 lat/lng 喂给高德即可。
 */
class AmapPhotoMapPlatformView(
    context: Context,
    messenger: BinaryMessenger,
    viewId: Int,
    initialParams: Map<String, Any?>?,
) : PlatformView, MethodChannel.MethodCallHandler {

    private val container = MapTouchFrameLayout(context)
    private val channel = MethodChannel(messenger, "${AmapPhotoMapConfig.VIEW_TYPE}_$viewId")
    private val disposed = AtomicBoolean(false)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var mapView: TextureMapView? = null
    private var aMap: AMap? = null
    private val markers = mutableListOf<Marker>()
    private var mapLoaded = false
    private var idlePosted = false

    /** 相机空闲防抖 250ms（规格 §3.2）。 */
    private val idleRunnable = Runnable {
        idlePosted = false
        val map = aMap ?: return@Runnable
        if (disposed.get() || !mapLoaded) return@Runnable
        val b = map.projection.visibleRegion.latLngBounds ?: return@Runnable
        channel.invokeMethod("onCameraIdle", mapOf(
            "minLat" to b.southwest.latitude,
            "maxLat" to b.northeast.latitude,
            "minLng" to b.southwest.longitude,
            "maxLng" to b.northeast.longitude,
            "zoom" to map.cameraPosition.zoom.toDouble(),
        ))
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
                        if (disposed.get()) return
                        if (idlePosted) mainHandler.removeCallbacks(idleRunnable)
                        idlePosted = true
                        mainHandler.postDelayed(idleRunnable, 250L)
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
        mainHandler.post {
            if (disposed.get()) return@post
            markers.forEach { it.remove() }
            markers.clear()
            val raw = params["clusters"] as? List<*>
            raw?.forEach { entry ->
                val m = entry as? Map<*, *> ?: return@forEach
                val lat = (m["lat"] as? Number)?.toDouble() ?: return@forEach
                val lng = (m["lng"] as? Number)?.toDouble() ?: return@forEach
                val count = (m["count"] as? Number)?.toInt() ?: 1
                val cid = (m["id"] ?: "").toString()
                val ids = (m["photo_ids"] as? List<*>)?.map { it.toString() } ?: emptyList()
                val marker = map.addMarker(
                    MarkerOptions()
                        .position(LatLng(lat, lng))
                        .icon(BitmapDescriptorFactory.fromBitmap(badgeIcon(count)))
                        .anchor(0.5f, 0.5f),
                )
                marker?.let {
                    markers.add(it)
                    // 点簇回调：把 clusterId + photoIds 交回 Flutter（单点直进查看器由 Dart 判）
                    it.setObject(cid)
                    clusterIndex[cid] = ids
                }
            }
            map.setOnMarkerClickListener { mk ->
                val cid = (mk.`object` as? String) ?: ""
                val ids = clusterIndex[cid] ?: emptyList<String>()
                channel.invokeMethod("onClusterTap", mapOf(
                    "clusterId" to cid,
                    "photoIds" to ids,
                ))
                true
            }
            val fit = params["fitBounds"] as? Map<*, *>
            if (fit != null) {
                val bounds = boundsOf(fit)
                if (bounds != null) {
                    map.moveCamera(CameraUpdateFactory.newLatLngBounds(bounds, 80))
                }
            }
        }
    }

    private val clusterIndex = mutableMapOf<String, List<String>>()

    private fun boundsOf(fit: Map<*, *>): LatLngBounds? {
        val minLat = (fit["min_lat"] as? Number)?.toDouble() ?: return null
        val maxLat = (fit["max_lat"] as? Number)?.toDouble() ?: return null
        val minLng = (fit["min_lng"] as? Number)?.toDouble() ?: return null
        val maxLng = (fit["max_lng"] as? Number)?.toDouble() ?: return null
        return LatLngBounds(LatLng(minLat, minLng), LatLng(maxLat, maxLng))
    }

    /** 数量徽标气泡：圆形 + 计数文字（1 时只画圆点）。 */
    private fun badgeIcon(count: Int): Bitmap {
        val size = 96
        val bmp = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bmp)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        paint.color = Color.parseColor("#E05A7A")
        canvas.drawCircle(size / 2f, size / 2f, size / 2f - 6f, paint)
        paint.color = Color.WHITE
        paint.textAlign = Paint.Align.CENTER
        paint.typeface = Typeface.DEFAULT_BOLD
        paint.textSize = if (count > 99) 34f else 42f
        val label = if (count > 99) "99+" else count.toString()
        val cy = size / 2f - (paint.descent() + paint.ascent()) / 2f
        canvas.drawText(label, size / 2f, cy, paint)
        return bmp
    }

    override fun getView(): View = container

    override fun dispose() {
        if (!disposed.compareAndSet(false, true)) return
        mainHandler.removeCallbacks(idleRunnable)
        channel.setMethodCallHandler(null)
        markers.clear()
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
