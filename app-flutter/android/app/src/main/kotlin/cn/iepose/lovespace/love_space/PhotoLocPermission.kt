package cn.iepose.lovespace.love_space

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * 2.9.3 原图入口定位权限网关（`cn.iepose.lovespace/photo_loc_perm`）。
 *
 * 背景（修复令 2026-12-02 定界）：应用未持 ACCESS_MEDIA_LOCATION 时，安卓在经系统
 * 选图通道（SAF / 相册 Provider）交付媒体时会**抹除 EXIF 定位**——实测交付件 GPS
 * 已是 0/0 空占位、Ref 空。补该权限 + 运行时申请后，交付件才保留真实定位。
 *
 * 只做两件事：查状态、申请一次。不阻断选图（拒绝就照常打开，只是这次可能没定位）。
 */
object PhotoLocPermission {
    const val CHANNEL = "cn.iepose.lovespace/photo_loc_perm"
    private const val REQ_CODE = 0x1E01

    private var channel: MethodChannel? = null
    private var pending: MethodChannel.Result? = null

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
                        // 已在申请中：不重复弹系统框，直接回未授（Dart 侧会照常打开选图）
                        result.success("denied")
                        return@setMethodCallHandler
                    }
                    pending = result
                    try {
                        ActivityCompat.requestPermissions(
                            activity,
                            arrayOf(Manifest.permission.ACCESS_MEDIA_LOCATION),
                            REQ_CODE,
                        )
                    } catch (t: Throwable) {
                        pending = null
                        result.success("denied")
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    fun isGranted(ctx: Context): Boolean =
        ContextCompat.checkSelfPermission(
            ctx,
            Manifest.permission.ACCESS_MEDIA_LOCATION,
        ) == PackageManager.PERMISSION_GRANTED

    /** MainActivity.onRequestPermissionsResult 转发到此；返回 true 表示本通道已消费。 */
    fun onRequestResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQ_CODE) return false
        val ok = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        pending?.success(if (ok) "granted" else "denied")
        pending = null
        return true
    }
}
