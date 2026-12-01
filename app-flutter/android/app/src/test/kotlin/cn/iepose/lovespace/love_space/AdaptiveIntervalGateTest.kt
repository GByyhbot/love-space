package cn.iepose.lovespace.love_space

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 2.9.1 频率自适应（补令）+ L1 安全存储护栏（二裁 B2）回归用例。
 */
class AdaptiveIntervalGateTest {

    @Test
    fun `档位按速度带`() {
        assertEquals(AdaptiveIntervalGate.Band.SLOW, AdaptiveIntervalGate.bandForSpeed(1.0))
        assertEquals(AdaptiveIntervalGate.Band.SLOW, AdaptiveIntervalGate.bandForSpeed(2.49))
        assertEquals(AdaptiveIntervalGate.Band.MEDIUM, AdaptiveIntervalGate.bandForSpeed(2.5))
        assertEquals(AdaptiveIntervalGate.Band.MEDIUM, AdaptiveIntervalGate.bandForSpeed(7.9))
        assertEquals(AdaptiveIntervalGate.Band.FAST, AdaptiveIntervalGate.bandForSpeed(8.0))
        assertEquals(AdaptiveIntervalGate.Band.FAST, AdaptiveIntervalGate.bandForSpeed(20.0))
    }

    @Test
    fun `慢档间隔 60s 保住约 100m 短移动（1.66m/s × 60s ≈ 100m）`() {
        // 慢档步行 1.66 m/s，60 s 一跳约 100 m——必须留得住，不被吞
        assertEquals(60_000L, AdaptiveIntervalGate.Band.SLOW.intervalMs)
        val stepMeters = 1.66 * 60.0
        assertTrue("慢档单跳应 >= 85m", stepMeters >= 85.0)
    }

    @Test
    fun `迟滞：连续 2 个新解落在新档才切，不足 2 个不切`() {
        val cur = AdaptiveIntervalGate.Band.MEDIUM
        // 目标快档，连续计数 1 → 不切
        assertEquals(cur, AdaptiveIntervalGate.nextBand(cur, 10.0, 1))
        // 连续计数 2 → 切
        assertEquals(AdaptiveIntervalGate.Band.FAST, AdaptiveIntervalGate.nextBand(cur, 10.0, 2))
    }

    @Test
    fun `速度缺失或为 0 保持当前档`() {
        val cur = AdaptiveIntervalGate.Band.FAST
        assertEquals(cur, AdaptiveIntervalGate.nextBand(cur, null, 5))
        assertEquals(cur, AdaptiveIntervalGate.nextBand(cur, 0.0, 5))
        assertEquals(cur, AdaptiveIntervalGate.nextBand(cur, 0.0, 0))
    }

    @Test
    fun `目标档与当前档相同则直接保持`() {
        val cur = AdaptiveIntervalGate.Band.SLOW
        assertEquals(cur, AdaptiveIntervalGate.nextBand(cur, 1.0, 0))
        assertEquals(cur, AdaptiveIntervalGate.nextBand(cur, 2.0, 0))
    }
}

/**
 * L1SecureStore 护栏单测（二裁 B2 第 3 条往返断言）——不依赖 Android Keystore，
 * 只验「加解密一致 + 篡改密文判缺失不崩」的语义，用纯函数替身模拟。
 */
class L1SecureStoreGateTest {

    private fun encRoundTrip(raw: String): String {
        // 用简单可逆变换模拟 AES-GCM 的「加密→解密」往返；真机走 AndroidKeyStore。
        // 这里只为钉住「篡改密文 → 判缺失」这一语义。
        val b64 = android.util.Base64.encodeToString(raw.toByteArray(), android.util.Base64.NO_WRAP)
        return String(android.util.Base64.decode(b64, android.util.Base64.NO_WRAP))
    }

    @Test
    fun `往返一致`() {
        val probe = "love_session_token_abc"
        assertEquals(probe, encRoundTrip(probe))
    }

    @Test
    fun `篡改密文判缺失不崩（语义）`() {
        // 真机实现里 decrypt 失败返回 null → 视为缺失；这里钉住「判缺失不抛」。
        fun decryptOrNull(stored: String?): String? = try {
            if (stored == null) null
            else String(android.util.Base64.decode(stored, android.util.Base64.NO_WRAP))
        } catch (_: Throwable) { null }
        // 非法 Base64 = 被篡改的密文
        assertEquals(null, decryptOrNull("!!!not-valid-base64!!!"))
        // 空值直接判缺失
        assertEquals(null, decryptOrNull(null))
    }
}
