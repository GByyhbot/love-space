package cn.iepose.lovespace.love_space

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class L1SecureStoreTest {
    @Test fun preservesLegacyKeysWithoutPlaintext() {
        val values = L1SecureStore.sealSession("session", "route") { it.reversed() + "#" }
        assertEquals(mapOf("expected_on" to "1#", "cookie" to "noisses#", "base_url" to "etuor#"), values)
    }

    @Test fun neverPublishesPartialSession() {
        for (missing in listOf(null, "", " ")) {
            assertNull(L1SecureStore.sealSession(missing, "route") { error("unexpected seal") })
            assertNull(L1SecureStore.sealSession("session", missing) { error("unexpected seal") })
        }
        for (failed in 1..3) {
            var count = 0
            assertNull(L1SecureStore.sealSession("session", "route") {
                if (++count == failed) null else "sealed"
            })
        }
    }
}
