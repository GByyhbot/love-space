package cn.iepose.lovespace.love_space

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * 2.9.3/2.9.4 原图入口定位权限与 MediaStore 坐标网关（`cn.iepose.lovespace/photo_loc_perm`）。
 *
 * 口径：
 * - Android 13+ (API 33+): `READ_MEDIA_IMAGES` + `ACCESS_MEDIA_LOCATION`
 * - Android 10–12 (API 29–32): `READ_EXTERNAL_STORAGE` + `ACCESS_MEDIA_LOCATION`
 * - Android 9 及以下 (<29): `READ_EXTERNAL_STORAGE`
 * - HyperOS 下用户随时可在系统设置切换或选「仅部分照片」：不缓存状态，每次实时 checkSelfPermission；
 *   选部分照片时 `READ_MEDIA_IMAGES` 为 denied，查不到即静默降级无定位，不报错、不阻断选图。
 */
object PhotoLocPermission {
    const val CHANNEL = "cn.iepose.lovespace/photo_loc_perm"
    private const val REQ_CODE = 0x1E01

    private var channel: MethodChannel? = null
    private var pending: MethodChannel.Result? = null
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    fun requiredPermissions(): Array<String> = when {
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU -> arrayOf(
            Manifest.permission.READ_MEDIA_IMAGES,
            Manifest.permission.ACCESS_MEDIA_LOCATION,
        )
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q -> arrayOf(
            Manifest.permission.READ_EXTERNAL_STORAGE,
            Manifest.permission.ACCESS_MEDIA_LOCATION,
        )
        else -> arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)
    }

    fun register(messenger: BinaryMessenger, activity: MainActivity) {
        val ch = MethodChannel(messenger, CHANNEL)
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(if (isGranted(activity)) "granted" else "denied")
                "request" -> {
                    if (isGranted(activity)) {
                        result.success("granted")
                        return@setMethodCallHandler
                    }
                    if (pending != null) {
                        result.success("denied")
                        return@setMethodCallHandler
                    }
                    pending = result
                    try {
                        ActivityCompat.requestPermissions(
                            activity,
                            requiredPermissions(),
                            REQ_CODE,
                        )
                    } catch (_: Throwable) {
                        pending = null
                        result.success("denied")
                    }
                }
                "resolveGps" -> {
                    val args = call.arguments as? Map<*, *>
                    val uri = args?.get("uri")?.toString()
                    val path = args?.get("path")?.toString().orEmpty()
                    val name = args?.get("name")?.toString().orEmpty()
                    val size = (args?.get("size") as? Number)?.toLong() ?: 0L
                    val appCtx = activity.applicationContext
                    ioExecutor.execute {
                        val gps = try {
                            PhotoMediaLocation.resolveGps(appCtx, uri, path, name, size)
                        } catch (_: Throwable) {
                            null
                        }
                        mainHandler.post {
                            if (gps != null) {
                                result.success(mapOf("lat" to gps.first, "lng" to gps.second))
                            } else {
                                result.success(null)
                            }
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    fun isGranted(ctx: Context): Boolean = requiredPermissions().all { perm ->
        ContextCompat.checkSelfPermission(ctx, perm) == PackageManager.PERMISSION_GRANTED
    }

    /** MainActivity.onRequestPermissionsResult 转发到此；返回 true 表示本通道已消费。 */
    fun onRequestResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQ_CODE) return false
        val ok = grantResults.isNotEmpty() &&
            grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        pending?.success(if (ok) "granted" else "denied")
        pending = null
        return true
    }
}
