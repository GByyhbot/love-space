package cn.iepose.lovespace.love_space

import android.os.Bundle
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine

/**
 * 🔴 2.8.0 第 0 步 fix5 根因修复（真机 MissingPluginException 实证）：
 * manifest activity 此前直接指向 audio_service 插件的
 * com.ryanheise.audioservice.AudioServiceActivity——本类（含
 * PeerLocNative.register 的 configureFlutterEngine）从未被实例化，
 * 原生 channel 不存在 → 前四轮 Dart→原生调用全部 MissingPluginException。
 * 修法：本类改为继承 AudioServiceActivity（audio_service 官方支持的自定义
 * Activity 口径，媒体前台服务行为不变）并接管 manifest activity 声明。
 */
class MainActivity : AudioServiceActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 主线程预初始化高德 SDK 并首载 libAMapSDK_MAP_v9_8_3.so，确保 JNI_OnLoad
        // 在应用 ClassLoader 上下文完成，避免 GL 线程首载 FindClass 返回 null 触发 SIGABRT。
        AmapPreload.initOnMainThread(this)
        DeviceStateChannel.registerForFgsOnce(this)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // 2.8.0 第 0 步 · 路线 B：原生 LocationManager 采集桥
        //（MethodChannel peer_loc/native：toggle/status/exportFatal 一口价）
        PeerLocNative.register(flutterEngine.dartExecutor.binaryMessenger, this)
        // 2.9.3 原图入口定位权限（ACCESS_MEDIA_LOCATION，缺它系统会抹 EXIF 定位）
        PhotoLocPermission.register(flutterEngine.dartExecutor.binaryMessenger, this)
        DeviceStateChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
        // 高德 3D 地图配置与轨迹大图 PlatformView（仅轨迹页签大图使用）
        AmapConfigChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
        VideoPosterChannel.register(flutterEngine.dartExecutor.binaryMessenger)
        HomeWidgetChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
        BiometricAuthChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
        AutoLedgerChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
        HppEngineChannel.register(flutterEngine.dartExecutor.binaryMessenger, this)
        flutterEngine.platformViewsController.registry.registerViewFactory(
            AmapConfigChannel.VIEW_TYPE,
            AmapTrackViewFactory(flutterEngine.dartExecutor.binaryMessenger)
        )
        // 2.9.2 照片地图（独立视图类型，与轨迹页互不影响）
        flutterEngine.platformViewsController.registry.registerViewFactory(
            AmapPhotoMapConfig.VIEW_TYPE,
            AmapPhotoMapViewFactory(flutterEngine.dartExecutor.binaryMessenger)
        )
    }

    /** B2：统一把权限申请结果回传给 PhotoLocPermission 与 PeerLocNative 通道。 */
    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        if (PhotoLocPermission.onRequestResult(requestCode, grantResults)) return
        if (PeerLocNative.instance.onRequestPermissionsResult(requestCode, permissions, grantResults)) return
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }
}
