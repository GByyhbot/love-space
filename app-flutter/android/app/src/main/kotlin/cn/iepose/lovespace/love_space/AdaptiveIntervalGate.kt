package cn.iepose.lovespace.love_space

/**
 * 定位频率自适应（Muse 2026-12-01 补令）：按实测速度三档选请求间隔。
 *
 * 目标空间间距约 60–150 m，慢档必须保住约 100 m 的短距离移动（机主地面真值）。
 *
 * | 档   | 速度带            | 请求间隔 |
 * |------|-------------------|----------|
 * | 慢   | < 2.5 m/s（步行） | 60 s（≈85 m）|
 * | 中   | 2.5–8 m/s         | 30 s（现行值）|
 * | 快   | ≥ 8 m/s（开车）   | 15 s |
 *
 * 迟滞：连续 2 个新解落在新档速度带才切档，防临界速度来回跳档。
 * 速度缺失 / 为 0 时保持当前档（不因一次静默点误降档）。
 */
internal object AdaptiveIntervalGate {
    enum class Band(val intervalMs: Long, val label: String) {
        SLOW(60_000L, "慢"),
        MEDIUM(30_000L, "中"),
        FAST(15_000L, "快"),
    }

    const val SLOW_MAX_SPEED = 2.5      // m/s
    const val FAST_MIN_SPEED = 8.0      // m/s
    const val HYSTERESIS_COUNT = 2      // 连续 N 个新解才切档

    fun bandForSpeed(speed: Double): Band = when {
        speed < SLOW_MAX_SPEED -> Band.SLOW
        speed < FAST_MIN_SPEED -> Band.MEDIUM
        else -> Band.FAST
    }

    /** 无速度 / 速度 0 → 保持当前档（不做降档）。 */
    fun hasUsableSpeed(speed: Double?): Boolean =
        speed != null && speed > 0.0

    /**
     * 迟滞选档纯函数：
     * - 无速度 → 返回当前档（保持）；
     * - 有速度 → 若 [consecutiveInTarget] 个连续新解都在目标档，返回目标档；否则返回当前档。
     *
     * [consecutiveInTarget] 是「连续落在当前目标档的计数」，由调用方维护。
     */
    fun nextBand(current: Band, speed: Double?, consecutiveInTarget: Int): Band {
        if (!hasUsableSpeed(speed)) return current
        val target = bandForSpeed(speed)
        if (target == current) return current
        return if (consecutiveInTarget >= HYSTERESIS_COUNT) target else current
    }
}
