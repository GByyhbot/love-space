package cn.iepose.lovespace.love_space

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * C2 点位采样启用态判定单测：
 * 在 30m/60m 窗口之间无常驻定位监听时，只要已武装周期调度且未被政策停用即为运行中。
 */
class CollectorRunningTest {

    @Test
    fun `点位模式已武装且未停用即运行中`() {
        assertTrue(CollectorRunningGate.isRunning(samplingScheduled = true, policyHalted = false))
    }

    @Test
    fun `未武装或政策停用时均未运行`() {
        assertFalse(CollectorRunningGate.isRunning(samplingScheduled = false, policyHalted = false))
        assertFalse(CollectorRunningGate.isRunning(samplingScheduled = true, policyHalted = true))
        assertFalse(CollectorRunningGate.isRunning(samplingScheduled = false, policyHalted = true))
    }
}
