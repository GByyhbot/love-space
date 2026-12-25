package cn.iepose.lovespace.love_space

import android.app.AlarmManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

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

    // Match the existing C2 identities so an upgrade can retire scheduled work
    // without touching the persisted expected-on flag or the L1 watchdog.
    internal const val POINT_WORK = "love-space-loc-sample"
    internal const val POINT_ALARM = "cn.iepose.lovespace.love_space.PEER_POINT_SAMPLE"
    internal const val POINT_ALARM_REQUEST = 0x5053

    internal fun retirePointSchedule(cancelAlarm: () -> Unit, cancelWork: (String) -> Unit) {
        cancelAlarm()
        cancelWork(POINT_WORK)
    }

    fun cancelPointSchedule(ctx: Context) {
        retirePointSchedule(
            cancelAlarm = {
                runCatching {
                    val intent = Intent(POINT_ALARM).setPackage(ctx.packageName)
                    val pending = PendingIntent.getBroadcast(
                        ctx, POINT_ALARM_REQUEST, intent,
                        PendingIntent.FLAG_NO_CREATE or PendingIntent.FLAG_IMMUTABLE,
                    )
                    if (pending != null) {
                        ctx.getSystemService(AlarmManager::class.java)?.cancel(pending)
                        pending.cancel()
                    }
                }.onFailure { android.util.Log.w("LocationWatchdog", "cancel point alarm failed") }
            },
            cancelWork = { name ->
                runCatching { WorkManager.getInstance(ctx.applicationContext).cancelUniqueWork(name) }
                    .onFailure { android.util.Log.w("LocationWatchdog", "cancel point work failed") }
            },
        )
    }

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

    /** 登出 / 401 时取消周期看门狗及残留的点位调度，防止退登后后台拉起旧会话采集。 */
    fun cancelWatchdog(ctx: Context) {
        cancelPointSchedule(ctx)
        runCatching { WorkManager.getInstance(ctx.applicationContext).cancelUniqueWork(WORK_NAME) }
            .onFailure { android.util.Log.w("LocationWatchdog", "cancel watchdog work failed") }
    }
}

class LocationWatchdogWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result {
        val atMs = System.currentTimeMillis()
        var expectedOn: Boolean? = null
        var running: Boolean? = null
        var action = "error"
        val collector = PeerLocNative.instance
        return try {
            val ctx = applicationContext
            LocationRecoveryDiagnostics.recordPluginState(ctx, "watchdog")
            LocationWatchdog.cancelPointSchedule(ctx)
            expectedOn = L1SecureStore.readExpectedOn(ctx)
            running = collector.collectorRunningPublic(ctx)
            action = when {
                !expectedOn -> "expected_off"
                running -> "already_running"
                // 高德 SDK 与队列状态要求主线程 Looper
                withContext(Dispatchers.Main) { collector.resumeFromWatchdog(ctx) } -> "resumed"
                else -> "resume_failed"
            }
            Result.success()
        } catch (_: Throwable) {
            Result.success()
        } finally {
            collector.recordWatchdogDiagnostics(atMs, expectedOn, running, action)
        }
    }
}
