package cn.iepose.lovespace.love_space

import com.amap.api.maps.AMapException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 2.8.8 1B 补修回归：白名单必须按**消息原文**匹配。
 *
 * 上一版 bug：拿 SDK 常量名（"FEATURE_GLTF_NOT_SUPPORT"）去比异常消息，
 * 而真机抛的是常量值（中文），白名单永远不命中 → GLTF 异常仍走致命路径。
 *
 * 本用例注入真实消息原文（中文），并断言 SDK 常量值就是这些中文，
 * 双向锁死：既防实现用错字符串，也防 SDK 升级悄悄改值。
 */
class AmapToleratedFeatureTest {

    @Test
    fun `SDK 常量值就是真机抛出的中文原文`() {
        println("TERRAIN=" + AMapException.FEATURE_TERRAIN_NOT_SUPPORT)
        println("GLTF=" + AMapException.FEATURE_GLTF_NOT_SUPPORT)
        println("MVT=" + AMapException.FEATURE_MVT_NOT_SUPPORT)
        assertEquals("GLTF功能不支持", AMapException.FEATURE_GLTF_NOT_SUPPORT)
        assertEquals("MVT功能不支持", AMapException.FEATURE_MVT_NOT_SUPPORT)
        assertTrue(
            AMapException.FEATURE_TERRAIN_NOT_SUPPORT.contains("地形图功能为计费能力"),
        )
    }

    @Test
    fun `三条真实消息原文都被消化（不 recordError、不降级）`() {
        assertTrue(AmapDiagnostics.isToleratedFeatureMessage("GLTF功能不支持"))
        assertTrue(AmapDiagnostics.isToleratedFeatureMessage("MVT功能不支持"))
        assertTrue(
            AmapDiagnostics.isToleratedFeatureMessage(
                "地形图功能为计费能力，请联系商务进行功能开通。",
            ),
        )
    }

    @Test
    fun `异常消息里夹带前缀也能命中（真机消息常带包壳）`() {
        assertTrue(
            AmapDiagnostics.isToleratedFeatureMessage(
                "AMapException: GLTF功能不支持, 详情见官网",
            ),
        )
    }

    @Test
    fun `第四类异常不消化，仍走致命路径（安全阀）`() {
        assertFalse(AmapDiagnostics.isToleratedFeatureMessage("网络连接失败"))
        assertFalse(AmapDiagnostics.isToleratedFeatureMessage("INVALID_USER_SCODE"))
        assertFalse(AmapDiagnostics.isToleratedFeatureMessage(""))
        assertFalse(AmapDiagnostics.isToleratedFeatureMessage(null))
    }
}
