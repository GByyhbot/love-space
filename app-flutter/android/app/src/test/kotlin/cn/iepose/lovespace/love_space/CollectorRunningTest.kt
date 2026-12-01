package cn.iepose.lovespace.love_space

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 换源修复令（2026-11-30）回归用例：把「amap 路径不碰 listeners」这个事实钉死。
 *
 * 首轮事故：运行判定仍用 `listeners.isNotEmpty()`，amap 路径从不 add listener
 * → toggle 恒判失败（31 条 fatal）、status 恒「未运行」、心跳永不武装。
 */
class CollectorRunningTest {

    @Test
    fun `amap 源只看高德客户端，不看原生监听列表`() {
        // amap 起来了、listeners 为空 → 就是在跑（这正是首轮误判的场景）
        assertTrue(CollectorRunningGate.isRunning("amap", true, 0))
        // amap 没起来、listeners 为空 → 没在跑（看门狗回退前）
        assertFalse(CollectorRunningGate.isRunning("amap", false, 0))
        // 🔴 amap 源下 listeners 有值也不代表在跑（高德才是实际源）
        assertFalse(CollectorRunningGate.isRunning("amap", false, 3))
    }

    @Test
    fun `native 源只看原生监听列表，不看高德`() {
        assertTrue(CollectorRunningGate.isRunning("native", false, 1))
        assertFalse(CollectorRunningGate.isRunning("native", false, 0))
        // 🔴 native 源下高德客户端在跑也不算数（回退后高德已停，这里防串味）
        assertFalse(CollectorRunningGate.isRunning("native", true, 0))
    }

    @Test
    fun `零新解看门狗：两个周期仍零新解零回调才判死`() {
        val interval = AmapLocSource.INTERVAL_MS
        // 刚好两个周期 → 判死
        assertTrue(AmapZeroFixGate.shouldFallback(interval * 2, interval, 0, 0))
        // 不足两个周期 → 不判死（给它时间）
        assertFalse(AmapZeroFixGate.shouldFallback(interval * 2 - 1, interval, 0, 0))
        // 已有新解 → 不判死
        assertFalse(AmapZeroFixGate.shouldFallback(interval * 3, interval, 1, 1))
        // 有回调但零新解（例如全是 error / 护栏丢弃）→ 不判死，交诊断归因
        assertFalse(AmapZeroFixGate.shouldFallback(interval * 3, interval, 0, 5))
    }
}

/**
 * 心跳补点源标识（Muse 2026-12-01 裁定）：跟随派生源，取不到跟随当前源。
 * 事故背景：心跳点一律不带 provider → 落库全记 native（12-01 对账 41 条 native 全是它）。
 */
class HeartbeatProviderGateTest {

    @org.junit.Test
    fun `派生源优先`() {
        org.junit.Assert.assertEquals("amap", HeartbeatProviderGate.pick("amap", "native"))
        org.junit.Assert.assertEquals("native", HeartbeatProviderGate.pick("native", "amap"))
    }

    @org.junit.Test
    fun `取不到派生源时跟随当前生效源`() {
        org.junit.Assert.assertEquals("amap", HeartbeatProviderGate.pick(null, "amap"))
        org.junit.Assert.assertEquals("native", HeartbeatProviderGate.pick("", "native"))
        org.junit.Assert.assertEquals("amap", HeartbeatProviderGate.pick("garbage", "amap"))
    }
}
