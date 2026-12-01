package cn.iepose.lovespace.love_space

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit

/**
 * L1 被杀自恢复 · 机制 B：WorkManager 周期看门狗（Muse 2026-12-01）。
 *
 * 周期 ≥15 min，醒来只做一件事：`expected_on && !collectorRunning` →
 * 调同一个 `ensureResumedFromPersisted`；其余情况立即返回。
 * 不收点、不上报、不新增其他定时器。
 *
 * HyperOS 上周期任务不可靠是已知事实，本机制定位就是「有机会就拉一把」，
 * 不为它加任何激进保活（零 GMS、无双进程守护、无 1px 活动、无电池白名单诱导）。
 */
object LocationWatchdog {
    private const val WORK_NAME = "love-space-loc-watchdog"
    private const val INTERVAL_MINUTES = 15L

    /** 幂等注册（toggle 成功 / 冷启动时调用；ExistingPeriodicWorkPolicy.KEEP 防重复）。 */
    fun ensureScheduled(ctx: Context) {
        try {
            val request = PeriodicWorkRequestBuilder<LocationWatchdogWorker>(INTERVAL_MINUTES, TimeUnit.MINUTES)
                .build()
            WorkManager.getInstance(ctx.applicationContext)
                .enqueueUniquePeriodicWork(WORK_NAME, ExistingPeriodicWorkPolicy.KEEP, request)
        } catch (_: Throwable) {
            // 注册失败不致命：看门狗是兜底，恢复还靠 FGS 复活那条主路径
            android.util.Log.w("LocationWatchdog", "schedule failed")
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
            val running = PeerLocNative.instance.collectorRunningPublic(ctx)
            if (expectedOn && !running) {
                android.util.Log.i("LocationWatchdog", "expected_on && !running -> resume")
                PeerLocNative.instance.ensureResumedFromPersisted(ctx)
            }
            Result.success()
        } catch (_: Throwable) {
            Result.success()  // 看门狗失败不重试、不拖累，下个周期再试
        }
    }
}
