package cn.iepose.lovespace.love_space

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * C2 高德单次取点护栏与参数单测：
 * - 复用解名单（2/4/9 丢、1/5/6 放行）
 * - 坐标系分支（仅 WGS84 转 GCJ-02）
 * - 25s 微窗上限与 12s 原生回退门槛
 */
class AmapLocSourceGateTest {

    @Test
    fun `复用解三类一律丢`() {
        assertTrue(AmapLocGate.shouldDrop(2))
        assertTrue(AmapLocGate.shouldDrop(4))
        assertTrue(AmapLocGate.shouldDrop(9))
    }

    @Test
    fun `新解放行`() {
        for (t in intArrayOf(1, 5, 6, 8, 11, 0)) {
            assertFalse("type=$t 不该被护栏丢弃", AmapLocGate.shouldDrop(t))
        }
    }

    @Test
    fun `坐标系分支：只有 WGS84 需要转换`() {
        assertTrue(AmapLocGate.needsWgs84Conversion("WGS84"))
        assertTrue(AmapLocGate.needsWgs84Conversion("wgs84"))
        assertFalse(AmapLocGate.needsWgs84Conversion("GCJ02"))
        assertFalse(AmapLocGate.needsWgs84Conversion("gcj02"))
        assertFalse(AmapLocGate.needsWgs84Conversion(null))
        assertFalse(AmapLocGate.needsWgs84Conversion(""))
    }

    @Test
    fun `单次收敛微窗 25s 与原生兜底 12s 与配置对齐`() {
        assertEquals(25_000L, AmapLocSource.WINDOW_MS)
        assertEquals(12_000L, AmapLocSource.NATIVE_FALLBACK_AT_MS)
        assertEquals(LocationDebounceConfig.SAMPLE_WINDOW_MS, AmapLocSource.WINDOW_MS)
    }

    @Test
    fun `类型名映射`() {
        assertEquals("same_req", AmapLocGate.typeName(2))
        assertEquals("gps", AmapLocGate.typeName(1))
        assertEquals("wifi", AmapLocGate.typeName(5))
        assertEquals("cell", AmapLocGate.typeName(6))
        assertEquals("last_cache", AmapLocGate.typeName(9))
        assertEquals("type_42", AmapLocGate.typeName(42))
    }

    @Test
    fun `未采样时 running=false`() {
        val s = AmapLocSource.stats()
        assertFalse(s["running"] as Boolean)
        assertTrue((s["newFixes"] as Int) >= 0)
        assertTrue((s["dropped"] as Int) >= 0)
    }
}
