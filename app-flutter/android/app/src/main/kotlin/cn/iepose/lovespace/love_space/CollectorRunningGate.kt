package cn.iepose.lovespace.love_space

/**
 * 采集「在不在跑」的唯一口径（换源修复令 2026-11-30）。
 *
 * 首轮事故：amap 主源下从不往 `listeners` 加东西，而判定仍用 `listeners.isNotEmpty()`
 * → toggle 恒判失败、自检恒「未运行」、心跳永不武装（真机 31 条 fatal）。
 *
 * 抽成无 Android 依赖的纯对象：JVM 单测可直接钉死「amap 路径不看 listeners」。
 */
internal object CollectorRunningGate {
    fun isRunning(source: String, amapRunning: Boolean, nativeListeners: Int): Boolean =
        if (source == "amap") amapRunning else nativeListeners > 0
}

/**
 * 心跳补点的源标识（Muse 2026-12-01 裁定）：**跟随派生源点**的来源，
 * 取不到再跟随当前生效源。纯函数便于 JVM 单测，避免又出现
 * 「心跳点一律记 native」把 src 统计与分源门污染掉。
 */
internal object HeartbeatProviderGate {
    fun pick(derivedSource: String?, currentSource: String): String =
        if (derivedSource == "amap" || derivedSource == "native") derivedSource else currentSource
}
