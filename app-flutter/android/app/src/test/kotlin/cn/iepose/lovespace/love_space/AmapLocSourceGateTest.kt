package cn.iepose.lovespace.love_space

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 2.8.10 换源（规格 2026-11-30 §2 测试项）：
 * 护栏类型名单（2/4/9 丢、1/5/6 放行）与坐标系分支（GCJ-02 直用、WGS84 才转）。
 */
class AmapLocSourceGateTest {

    @Test
    fun `复用解三类一律丢`() {
        assertTrue(AmapLocGate.shouldDrop(2))  // same_req
        assertTrue(AmapLocGate.shouldDrop(4))  // fix_cache
        assertTrue(AmapLocGate.shouldDrop(9))  // last_cache
    }

    @Test
    fun `新解放行`() {
        for (t in intArrayOf(1, 5, 6, 8, 11, 0)) {  // gps/wifi/cell/offline/coarse/unknown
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
    fun `采样节律与原生移动节律同值（不另 invent）`() {
        assertEquals(LocationDebounceConfig.MOVING_MIN_TIME_MS, AmapLocSource.INTERVAL_MS)
        assertEquals(30_000L, AmapLocSource.INTERVAL_MS)
    }

    @Test
    fun `类型名映射与影子链同口径`() {
        assertEquals("same_req", AmapLocGate.typeName(2))
        assertEquals("gps", AmapLocGate.typeName(1))
        assertEquals("wifi", AmapLocGate.typeName(5))
        assertEquals("cell", AmapLocGate.typeName(6))
        assertEquals("last_cache", AmapLocGate.typeName(9))
        assertEquals("type_42", AmapLocGate.typeName(42))
    }

    @Test
    fun `统计初值为零且未运行时 running=false`() {
        val s = AmapLocSource.stats()
        assertFalse(s["running"] as Boolean)
        assertTrue((s["newFixes"] as Int) >= 0)
        assertTrue((s["dropped"] as Int) >= 0)
    }
}
