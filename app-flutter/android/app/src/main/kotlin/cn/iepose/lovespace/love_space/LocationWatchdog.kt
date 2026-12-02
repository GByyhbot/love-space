package cn.iepose.lovespace.love_space

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit

/**
 * C2 定位改点位采样 · WorkManager 主周期调度（30m / 60m）。
 *
 * 替代旧「15m 常驻位置 FGS 复苏看门狗」：进程划卡/Doze 过后由系统 `JobScheduler`
 * 按设定周期唤醒执行单次 25s 收敛取点 (`trigger="timer"`), 不维持常驻定位监听。
 */
object LocationWatchdog {
    private const val LEGACY_WORK_NAME = "love-space-loc-watchdog"
    private const val SAMPLE_WORK_NAME = "love-space-loc-sample"

    /** 幂等注册周期采样任务（切档位时 `replace=true` 更新周期，其余情况 KEEP）。 */
    fun ensureScheduled(
        ctx: Context,
        intervalMin: Int = LocationDebounceConfig.INTERVAL_DEFAULT_MIN,
        replace: Boolean = false,
    ) {
        try {
            val wm = WorkManager.getInstance(ctx.applicationContext)
            wm.cancelUniqueWork(LEGACY_WORK_NAME)
            val safeMin = PointSamplingGate.normalizeIntervalMin(intervalMin).toLong()
            val policy = if (replace) {
                ExistingPeriodicWorkPolicy.UPDATE
            } else {
                ExistingPeriodicWorkPolicy.KEEP
            }
            val request = PeriodicWorkRequestBuilder<LocationWatchdogWorker>(safeMin, TimeUnit.MINUTES)
                .build()
            wm.enqueueUniquePeriodicWork(SAMPLE_WORK_NAME, policy, request)
        } catch (_: Throwable) {
            android.util.Log.w("LocationWatchdog", "schedule sample work failed")
        }
    }

    fun cancel(ctx: Context) {
        try {
            val wm = WorkManager.getInstance(ctx.applicationContext)
            wm.cancelUniqueWork(LEGACY_WORK_NAME)
            wm.cancelUniqueWork(SAMPLE_WORK_NAME)
        } catch (_: Throwable) {
            android.util.Log.w("LocationWatchdog", "cancel sample work failed")
        }
    }
}

class LocationWatchdogWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result {
        return try {
            val ctx = applicationContext
            val expectedOn = L1SecureStore.readExpectedOn(ctx)
            if (expectedOn) {
                android.util.Log.i("LocationWatchdog", "sample work tick -> triggerSample(timer)")
                PeerLocNative.instance.triggerSampleFromBackground(ctx, "timer")
            }
            Result.success()
        } catch (_: Throwable) {
            Result.success()
        }
    }
}
