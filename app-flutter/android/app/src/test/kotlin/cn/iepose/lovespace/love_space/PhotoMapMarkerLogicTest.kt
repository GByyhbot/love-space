package cn.iepose.lovespace.love_space

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PhotoMapMarkerLogicTest {
    @Test
    fun `single photo hides badge and multi photo shows badge`() {
        assertFalse(PhotoMapMarkerLogic.shouldShowBadge(1))
        assertTrue(PhotoMapMarkerLogic.shouldShowBadge(2))
        assertTrue(PhotoMapMarkerLogic.shouldShowBadge(120))
    }

    @Test
    fun `badge label caps at 99 plus`() {
        assertEquals("2", PhotoMapMarkerLogic.badgeLabel(2))
        assertEquals("99", PhotoMapMarkerLogic.badgeLabel(99))
        assertEquals("99+", PhotoMapMarkerLogic.badgeLabel(100))
    }

    @Test
    fun `single point bounds detection prevents zero area camera lock`() {
        assertTrue(PhotoMapMarkerLogic.isSinglePointBounds(36.741, 36.741, 101.431, 101.431))
        assertFalse(PhotoMapMarkerLogic.isSinglePointBounds(36.729, 36.741, 101.431, 101.753))
    }
}
