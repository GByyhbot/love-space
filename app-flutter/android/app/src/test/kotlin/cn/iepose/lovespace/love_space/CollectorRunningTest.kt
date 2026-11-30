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
        assertTrue(PeerLocNative.isCollectorRunning(PeerLocNative.SOURCE_AMAP, true, 0))
        // amap 没起来、listeners 为空 → 没在跑（看门狗回退前）
        assertFalse(PeerLocNative.isCollectorRunning(PeerLocNative.SOURCE_AMAP, false, 0))
        // 🔴 amap 源下 listeners 有值也不代表在跑（高德才是实际源）
        assertFalse(PeerLocNative.isCollectorRunning(PeerLocNative.SOURCE_AMAP, false, 3))
    }

    @Test
    fun `native 源只看原生监听列表，不看高德`() {
        assertTrue(PeerLocNative.isCollectorRunning(PeerLocNative.SOURCE_NATIVE, false, 1))
        assertFalse(PeerLocNative.isCollectorRunning(PeerLocNative.SOURCE_NATIVE, false, 0))
        // 🔴 native 源下高德客户端在跑也不算数（回退后高德已停，这里防串味）
        assertFalse(PeerLocNative.isCollectorRunning(PeerLocNative.SOURCE_NATIVE, true, 0))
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
