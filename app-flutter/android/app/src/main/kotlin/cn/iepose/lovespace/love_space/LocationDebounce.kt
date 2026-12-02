package cn.iepose.lovespace.love_space

import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.atan2
import kotlin.math.cos
import kotlin.math.round
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Pure-Kotlin C2 point-sampling configuration & gates.
 * Zero android.* dependencies for deterministic JVM unit testing.
 */
object LocationDebounceConfig {
    // ── Single-fix convergence window ──
    const val MAX_ACCURACY_M = 150.0
    const val EARLY_EXIT_ACCURACY_M = 25.0
    const val SAMPLE_WINDOW_MS = 25_000L
    const val NATIVE_FALLBACK_AT_MS = 12_000L

    // ── Outlier & stationary gates ──
    const val MAX_IMPLIED_SPEED_MPS = 45.0
    const val SPIKE_MIN_DIST_M = 200.0
    const val STATIONARY_RADIUS_M = 50.0
    const val FORCE_POINT_INTERVAL_MS = 60 * 60_000L

    // ── Point sampling intervals & trigger cooldowns ──
    const val INTERVAL_DEFAULT_MIN = 30
    const val INTERVAL_SAVER_MIN = 60
    const val TIMER_COOLDOWN_RATIO = 0.80
    const val UNLOCK_COOLDOWN_MS = 5 * 60_000L
    const val NET_CHANGE_COOLDOWN_MS = 3 * 60_000L
    const val SIG_MOTION_COOLDOWN_MS = 5 * 60_000L

    // ── Failure upload backoff ──
    val BACKOFF_STEPS_MS = longArrayOf(60_000L, 120_000L, 300_000L, 600_000L)
}

data class RawFix(
    val lat: Double,
    val lng: Double,
    val acc: Double,
    val speed: Double?,
    val timeMs: Long,
)

enum class SampleAction {
    POINT,
    REFRESH_ONLY,
}

object LocationUtils {
    private const val GRID_STEP_DEG = 0.005

    fun gridRound(v: Double): Double = round(v / GRID_STEP_DEG) * GRID_STEP_DEG

    fun isValidAccuracy(acc: Double): Boolean =
        acc >= 0.0 && acc <= LocationDebounceConfig.MAX_ACCURACY_M

    fun haversineMeters(lat1: Double, lng1: Double, lat2: Double, lng2: Double): Double {
        val r = 6371000.0
        val dLat = (lat2 - lat1) * PI / 180.0
        val dLng = (lng2 - lng1) * PI / 180.0
        val phi1 = lat1 * PI / 180.0
        val phi2 = lat2 * PI / 180.0
        val s = sin(dLat / 2.0) * sin(dLat / 2.0) +
            cos(phi1) * cos(phi2) * sin(dLng / 2.0) * sin(dLng / 2.0)
        return r * 2.0 * atan2(sqrt(s), sqrt((1.0 - s).coerceAtLeast(0.0)))
    }

    fun isSpike(
        prevLat: Double,
        prevLng: Double,
        prevTimeMs: Long,
        lat: Double,
        lng: Double,
        timeMs: Long,
        maxSpeedMps: Double = LocationDebounceConfig.MAX_IMPLIED_SPEED_MPS,
    ): Boolean {
        val dtSec = (timeMs - prevTimeMs) / 1000.0
        if (dtSec < 1.0) return false
        val distM = haversineMeters(prevLat, prevLng, lat, lng)
        return distM > LocationDebounceConfig.SPIKE_MIN_DIST_M && (distM / dtSec) > maxSpeedMps
    }
}

/**
 * Pure decision gates for C2 sparse point sampling.
 */
object PointSamplingGate {
    val ALLOWED_TRIGGERS = setOf("timer", "unlock", "net_change", "sig_motion", "sos", "manual")

    fun normalizeIntervalMin(intervalMin: Int): Int =
        if (intervalMin == LocationDebounceConfig.INTERVAL_SAVER_MIN) {
            LocationDebounceConfig.INTERVAL_SAVER_MIN
        } else {
            LocationDebounceConfig.INTERVAL_DEFAULT_MIN
        }

    fun shouldTrigger(
        trigger: String,
        nowMs: Long,
        lastSampleAtMs: Long,
        intervalMin: Int,
        lastUnlockAtMs: Long = 0L,
        lastNetAtMs: Long = 0L,
        lastMotionAtMs: Long = 0L,
    ): Boolean {
        if (trigger !in ALLOWED_TRIGGERS) return false
        if (trigger == "sos" || trigger == "manual") return true
        val elapsedSinceLast = if (lastSampleAtMs > 0L) nowMs - lastSampleAtMs else Long.MAX_VALUE
        if (elapsedSinceLast < 0L) return false
        return when (trigger) {
            "timer" -> {
                val minGap = (normalizeIntervalMin(intervalMin) * 60_000L *
                    LocationDebounceConfig.TIMER_COOLDOWN_RATIO).toLong()
                lastSampleAtMs <= 0L || elapsedSinceLast >= minGap
            }
            "unlock" -> {
                val ownGap = if (lastUnlockAtMs > 0L) nowMs - lastUnlockAtMs else Long.MAX_VALUE
                elapsedSinceLast >= LocationDebounceConfig.UNLOCK_COOLDOWN_MS &&
                    ownGap >= LocationDebounceConfig.UNLOCK_COOLDOWN_MS
            }
            "net_change" -> {
                val ownGap = if (lastNetAtMs > 0L) nowMs - lastNetAtMs else Long.MAX_VALUE
                elapsedSinceLast >= LocationDebounceConfig.NET_CHANGE_COOLDOWN_MS &&
                    ownGap >= LocationDebounceConfig.NET_CHANGE_COOLDOWN_MS
            }
            "sig_motion" -> {
                val ownGap = if (lastMotionAtMs > 0L) nowMs - lastMotionAtMs else Long.MAX_VALUE
                elapsedSinceLast >= LocationDebounceConfig.SIG_MOTION_COOLDOWN_MS &&
                    ownGap >= LocationDebounceConfig.SIG_MOTION_COOLDOWN_MS
            }
            else -> false
        }
    }

    fun shouldEarlyExit(acc: Double): Boolean =
        acc >= 0.0 && acc <= LocationDebounceConfig.EARLY_EXIT_ACCURACY_M

    fun pickBestCandidate(candidates: List<RawFix>): RawFix? {
        var best: RawFix? = null
        for (c in candidates) {
            if (!LocationUtils.isValidAccuracy(c.acc)) continue
            if (best == null || c.acc < best.acc - 1e-6 ||
                (abs(c.acc - best.acc) <= 1e-6 && c.timeMs > best.timeMs)
            ) {
                best = c
            }
        }
        return best
    }

    fun classifyDisplacement(
        lat: Double,
        lng: Double,
        lastPointLat: Double?,
        lastPointLng: Double?,
        lastPointWallMs: Long,
        nowWallMs: Long,
        gridStreet: Boolean,
    ): SampleAction {
        if (lastPointLat == null || lastPointLng == null || lastPointWallMs <= 0L) {
            return SampleAction.POINT
        }
        if (gridStreet) {
            val prevLatG = LocationUtils.gridRound(lastPointLat)
            val prevLngG = LocationUtils.gridRound(lastPointLng)
            val curLatG = LocationUtils.gridRound(lat)
            val curLngG = LocationUtils.gridRound(lng)
            if (abs(prevLatG - curLatG) > 1e-6 || abs(prevLngG - curLngG) > 1e-6) {
                return SampleAction.POINT
            }
        }
        if (nowWallMs - lastPointWallMs >= LocationDebounceConfig.FORCE_POINT_INTERVAL_MS) {
            return SampleAction.POINT
        }
        val distM = LocationUtils.haversineMeters(lastPointLat, lastPointLng, lat, lng)
        return if (distM >= LocationDebounceConfig.STATIONARY_RADIUS_M) {
            SampleAction.POINT
        } else {
            SampleAction.REFRESH_ONLY
        }
    }
}

class FailureBackoff {
    var step: Int = 0
        private set

    fun recordSuccess() {
        step = 0
    }

    fun recordFailure(): Long {
        val steps = LocationDebounceConfig.BACKOFF_STEPS_MS
        val delay = steps[step.coerceIn(0, steps.lastIndex)]
        if (step < steps.lastIndex) step += 1
        return delay
    }

    fun reset() {
        step = 0
    }
}
