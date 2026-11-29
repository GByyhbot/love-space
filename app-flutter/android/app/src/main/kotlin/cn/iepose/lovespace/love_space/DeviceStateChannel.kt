package cn.iepose.lovespace.love_space

import android.content.Context
import android.os.PowerManager
import com.pravera.flutter_foreground_task.FlutterForegroundTaskLifecycleListener
import com.pravera.flutter_foreground_task.FlutterForegroundTaskPlugin
import com.pravera.flutter_foreground_task.FlutterForegroundTaskStarter
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 2.8.8 通知延迟埋点：向主引擎与 FGS 后台引擎提供系统亮/熄屏判定（PowerManager.isInteractive）。
 * 仅调用系统只读 API，无后台保活或唤醒锁副作用。
 */
object DeviceStateChannel {
    const val CHANNEL = "love_space/device_state"
    private val fgsListenerRegistered = AtomicBoolean(false)

    fun register(messenger: BinaryMessenger, context: Context) {
        val appCtx = context.applicationContext ?: context
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "isInteractive" -> {
                    val pm = appCtx.getSystemService(Context.POWER_SERVICE) as? PowerManager
                    result.success(pm?.isInteractive == true)
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * 进程级仅注册一次 FGS 任务生命周期监听，且只捕获 applicationContext，
     * 确保 Activity 销毁后若 FGS 引擎重建仍能获得 love_space/device_state 通道且不泄漏 Activity。
     */
    fun registerForFgsOnce(context: Context) {
        if (!fgsListenerRegistered.compareAndSet(false, true)) return
        val appCtx = context.applicationContext ?: context
        FlutterForegroundTaskPlugin.addTaskLifecycleListener(
            object : FlutterForegroundTaskLifecycleListener {
                override fun onEngineCreate(flutterEngine: FlutterEngine?) {
                    val messenger = flutterEngine?.dartExecutor?.binaryMessenger ?: return
                    register(messenger, appCtx)
                }

                override fun onTaskStart(starter: FlutterForegroundTaskStarter) {}
                override fun onTaskRepeatEvent() {}
                override fun onTaskDestroy() {}
                override fun onEngineWillDestroy() {}
            }
        )
    }
}
