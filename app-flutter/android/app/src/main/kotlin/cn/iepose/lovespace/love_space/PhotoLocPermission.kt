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
 * Pure-Kotlin gate for photo & media-location permissions (including Android 14+ partial access).
 */
internal object PhotoPermissionGate {
    const val SDK_UPSIDE_DOWN_CAKE = 34
    const val SDK_TIRAMISU = 33
    const val SDK_Q = 29

    fun computeStatus(
        sdkInt: Int,
        readImages: Boolean,
        accessMediaLocation: Boolean,
        readExternalStorage: Boolean,
        readVisualSelected: Boolean,
    ): String = when {
        sdkInt >= SDK_UPSIDE_DOWN_CAKE -> when {
            readImages && accessMediaLocation -> "granted"
            readVisualSelected -> "partial"
            else -> "denied"
        }
        sdkInt >= SDK_TIRAMISU -> if (readImages && accessMediaLocation) "granted" else "denied"
        sdkInt >= SDK_Q -> if (readExternalStorage && accessMediaLocation) "granted" else "denied"
        else -> if (readExternalStorage) "granted" else "denied"
    }
}

/**
 * 原图入口定位权限与 MediaStore 坐标网关（`cn.iepose.lovespace/photo_loc_perm`）。
 *
 * B2 升级：
 * - Android 14+ (API 34+): 支持「仅允许访问部分照片」（`READ_MEDIA_VISUAL_USER_SELECTED` -> `"partial"`），
 *   不把半授权误判为 `denied`；
 * - Android 13 (API 33): `READ_MEDIA_IMAGES` + `ACCESS_MEDIA_LOCATION`
 * - Android 10–12 (API 29–32): `READ_EXTERNAL_STORAGE` + `ACCESS_MEDIA_LOCATION`
 * - Android 9 及以下 (<29): `READ_EXTERNAL_STORAGE`
 */
object PhotoLocPermission {
    const val CHANNEL = "cn.iepose.lovespace/photo_loc_perm"
    private const val REQ_CODE = 0x1E01

    private var channel: MethodChannel? = null
    private var pending: MethodChannel.Result? = null
    private var appContext: Context? = null
    private val ioExecutor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    fun requiredPermissions(): Array<String> = when {
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE -> arrayOf(
            Manifest.permission.READ_MEDIA_IMAGES,
            Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED,
            Manifest.permission.ACCESS_MEDIA_LOCATION,
        )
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
        appContext = activity.applicationContext
        val ch = MethodChannel(messenger, CHANNEL)
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(currentStatus(activity))
                "request" -> {
                    val cur = currentStatus(activity)
                    if (cur == "granted" || cur == "partial") {
                        result.success(cur)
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

    fun currentStatus(ctx: Context): String {
        val readImages = ContextCompat.checkSelfPermission(
            ctx, Manifest.permission.READ_MEDIA_IMAGES) == PackageManager.PERMISSION_GRANTED
        val accessLoc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ContextCompat.checkSelfPermission(
                ctx, Manifest.permission.ACCESS_MEDIA_LOCATION) == PackageManager.PERMISSION_GRANTED
        } else {
            true
        }
        val readExt = ContextCompat.checkSelfPermission(
            ctx, Manifest.permission.READ_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED
        val readVisualSelected = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            ContextCompat.checkSelfPermission(
                ctx, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) == PackageManager.PERMISSION_GRANTED
        } else {
            false
        }
        return PhotoPermissionGate.computeStatus(
            sdkInt = Build.VERSION.SDK_INT,
            readImages = readImages,
            accessMediaLocation = accessLoc,
            readExternalStorage = readExt,
            readVisualSelected = readVisualSelected,
        )
    }

    fun isGranted(ctx: Context): Boolean = currentStatus(ctx) == "granted"

    /** MainActivity.onRequestPermissionsResult 转发到此；返回 true 表示本通道已消费。 */
    fun onRequestResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQ_CODE) return false
        val status = appContext?.let { currentStatus(it) } ?: run {
            val ok = grantResults.isNotEmpty() &&
                grantResults.all { it == PackageManager.PERMISSION_GRANTED }
            if (ok) "granted" else "denied"
        }
        pending?.success(status)
        pending = null
        return true
    }
}
