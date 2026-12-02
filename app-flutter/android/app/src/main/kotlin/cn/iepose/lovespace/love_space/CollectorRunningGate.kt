package cn.iepose.lovespace.love_space

/**
 * C2 点位采样「启用态」唯一口径（纯函数，JVM 单测直覆）：
 *
 * 点位模式下在两个 30m/60m 窗口之间 `AmapLocSource` 处于休眠态（无常驻监听），
 * 因此「采集是否在跑 (`collectorRunning`)」不再检查连续 listener 是否挂着，
 * 而是看「点位采样调度已武装 (`samplingScheduled`) 且未因政策停用 (`!policyHalted`)」。
 */
internal object CollectorRunningGate {
    fun isRunning(samplingScheduled: Boolean, policyHalted: Boolean): Boolean =
        samplingScheduled && !policyHalted
}
