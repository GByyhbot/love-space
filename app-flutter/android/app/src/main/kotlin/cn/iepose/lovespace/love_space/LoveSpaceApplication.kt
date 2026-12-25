package cn.iepose.lovespace.love_space

import android.app.Application
import android.content.Context
import com.pravera.flutter_foreground_task.FlutterForegroundTaskLifecycleListener
import com.pravera.flutter_foreground_task.FlutterForegroundTaskPlugin
import com.pravera.flutter_foreground_task.FlutterForegroundTaskStarter
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean

class LoveSpaceApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        LocationRecoveryDiagnostics.recordPluginState(this, "application")
        FgsLocationRecovery.registerOnce(this)
        DeviceStateChannel.registerForFgsOnce(this)
        LocationRecoveryDiagnostics.recordPreviousExit(this)
    }
}

internal object FgsLocationRecovery {
    private val registered = AtomicBoolean(false)

    fun registerOnce(context: Context) {
        if (!registered.compareAndSet(false, true)) return
        val appContext = context.applicationContext
        FlutterForegroundTaskPlugin.addTaskLifecycleListener(
            object : FlutterForegroundTaskLifecycleListener {
                override fun onEngineCreate(flutterEngine: FlutterEngine?) {
                    android.util.Log.i("LocationRecovery", "fgs onEngineCreate enginePresent=${flutterEngine != null}")
                    val messenger = flutterEngine?.dartExecutor?.binaryMessenger ?: return
                    MethodChannel(messenger, "peer_loc/native").setMethodCallHandler(
                        handler {
                            PeerLocNative.instance.resumeFromMessageService(appContext)
                        }
                    )
                }

                override fun onTaskStart(starter: FlutterForegroundTaskStarter) {}
                override fun onTaskRepeatEvent() {}
                override fun onTaskDestroy() {}
                override fun onEngineWillDestroy() {}
            }
        )
    }

    internal fun handler(resume: () -> Boolean) = MethodChannel.MethodCallHandler { call, result ->
        if (call.method == "ensureResumed") {
            result.success(resume())
        } else {
            result.notImplemented()
        }
    }
}
