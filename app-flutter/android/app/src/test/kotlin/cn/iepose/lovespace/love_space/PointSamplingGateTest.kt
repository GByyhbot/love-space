package cn.iepose.lovespace.love_space

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * C2 点位采样纯粹决策单测：触发冷却、25s 微窗选优、25m 提前收敛与 50m 静止保鲜。
 */
class PointSamplingGateTest {

    private val baseLat = 31.2304
    private val baseLng = 121.4737

    @Test
    fun triggers_enforceStrictWhitelistAndCooldowns() {
        val t0 = 1_000_000L
        // 非法或已淘汰的触发源（如 app switch）绝不放行
        assertFalse(PointSamplingGate.shouldTrigger("app_switch", t0 + 999_999L, t0, 30))

        // timer 需满足 >= 80% 设定周期（30m -> 24m）
        val m = 60_000L
        assertFalse(PointSamplingGate.shouldTrigger("timer", t0 + 23 * m, t0, 30))
        assertTrue(PointSamplingGate.shouldTrigger("timer", t0 + 24 * m, t0, 30))
        // 60m 档 -> 48m
        assertFalse(PointSamplingGate.shouldTrigger("timer", t0 + 47 * m, t0, 60))
        assertTrue(PointSamplingGate.shouldTrigger("timer", t0 + 48 * m, t0, 60))

        // unlock / sig_motion 5m 冷却，net_change 3m 冷却
        assertFalse(PointSamplingGate.shouldTrigger("unlock", t0 + 4 * m, t0, 30))
        assertTrue(PointSamplingGate.shouldTrigger("unlock", t0 + 5 * m, t0, 30))

        assertFalse(PointSamplingGate.shouldTrigger("net_change", t0 + 2 * m, t0, 30))
        assertTrue(PointSamplingGate.shouldTrigger("net_change", t0 + 3 * m, t0, 30))

        assertFalse(PointSamplingGate.shouldTrigger("sig_motion", t0 + 4 * m, t0, 30))
        assertTrue(PointSamplingGate.shouldTrigger("sig_motion", t0 + 5 * m, t0, 30))

        // sos / manual 无视冷却直通
        assertTrue(PointSamplingGate.shouldTrigger("sos", t0 + 1_000L, t0, 60))
        assertTrue(PointSamplingGate.shouldTrigger("manual", t0 + 1_000L, t0, 60))
    }

    @Test
    fun convergence_picksBestValidAndEarlyExitsAt25m() {
        assertTrue(PointSamplingGate.shouldEarlyExit(18.0))
        assertTrue(PointSamplingGate.shouldEarlyExit(25.0))
        assertFalse(PointSamplingGate.shouldEarlyExit(26.0))

        val candidates = listOf(
            RawFix(baseLat, baseLng, 220.0, 0.0, 100L), // >150m invalid
            RawFix(baseLat, baseLng, 85.0, 0.0, 200L),
            RawFix(baseLat + 0.0001, baseLng, 32.0, 0.0, 300L),
            RawFix(baseLat, baseLng, 120.0, 0.0, 400L),
        )
        val best = PointSamplingGate.pickBestCandidate(candidates)!!
        assertEquals(32.0, best.acc, 1e-6)

        assertNull(PointSamplingGate.pickBestCandidate(listOf(RawFix(baseLat, baseLng, 180.0, 0.0, 100L))))
    }

    @Test
    fun stationary_refreshesWithin50mUntilMovedOrOneHour() {
        val now = 1_700_000_000_000L
        // 首次冷启动无历史落点 -> 入库 POINT
        assertEquals(
            SampleAction.POINT,
            PointSamplingGate.classifyDisplacement(baseLat, baseLng, null, null, 0L, now, gridStreet = false),
        )

        // 20 分钟后仍在 20m 内 -> REFRESH_ONLY（不刷重复历史点）
        val lat20m = baseLat + 20.0 / 111_320.0
        assertEquals(
            SampleAction.REFRESH_ONLY,
            PointSamplingGate.classifyDisplacement(lat20m, baseLng, baseLat, baseLng, now - 20 * 60_000L, now, gridStreet = false),
        )

        // 超过 60 分钟即便仍在原地 -> 也产一次真实定时点
        assertEquals(
            SampleAction.POINT,
            PointSamplingGate.classifyDisplacement(lat20m, baseLng, baseLat, baseLng, now - 60 * 60_000L, now, gridStreet = false),
        )

        // 移动 >= 50m -> 入库 POINT
        val lat80m = baseLat + 80.0 / 111_320.0
        assertEquals(
            SampleAction.POINT,
            PointSamplingGate.classifyDisplacement(lat80m, baseLng, baseLat, baseLng, now - 10 * 60_000L, now, gridStreet = false),
        )
    }
}
