package cn.iepose.lovespace.love_space

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 2.9.4 原图定位 MediaStore 路线 · MediaIdParser 守卫单测（JVM，无 Android 依赖）。
 */
class MediaIdParserTest {

    @Test
    fun `extracts id from standard mediastore uri`() {
        assertEquals(
            1000215561L,
            MediaIdParser.extractCandidateId(
                "content://media/external/images/media/1000215561",
                "1000215561.jpg",
            ),
        )
        assertEquals(
            42L,
            MediaIdParser.extractCandidateId(
                "content://media/external_primary/images/media/42?requireOriginal=1",
                "IMG_0042.jpg",
            ),
        )
    }

    @Test
    fun `extracts id from photo picker and picker_get_content uris`() {
        assertEquals(
            1000215561L,
            MediaIdParser.extractCandidateId(
                "content://media/picker/0/com.android.providers.media.photopicker/media/1000215561",
                "1000215561.jpg",
            ),
        )
        assertEquals(
            1000000082L,
            MediaIdParser.extractCandidateId(
                "content://media/picker_get_content/0/com.android.providers.media.photopicker/media/1000000082",
                null,
            ),
        )
    }

    @Test
    fun `extracts id from media documents provider uri`() {
        assertEquals(
            1000215561L,
            MediaIdParser.extractCandidateId(
                "content://com.android.providers.media.documents/document/image%3A1000215561",
                "IMG_20261202_093025.jpg",
            ),
        )
        assertEquals(
            987654L,
            MediaIdParser.extractCandidateId(
                "content://com.android.providers.media.documents/document/image:987654",
                null,
            ),
        )
    }

    @Test
    fun `falls back to numeric filename only for five or more digits and rejects camera IMG names`() {
        assertEquals(1000215561L, MediaIdParser.extractCandidateId(null, "1000215561.jpg"))
        assertEquals(12345L, MediaIdParser.extractCandidateId("", "12345.heic"))
        assertNull(MediaIdParser.extractCandidateId(null, "1234.jpg"))
        assertNull(MediaIdParser.extractCandidateId(null, "IMG_20261202_093025.jpg"))
        assertNull(MediaIdParser.extractCandidateId("content://com.miui.gallery.open/raw/IMG_20261202.jpg", "IMG_20261202_093025.jpg"))
    }

    @Test
    fun `isValidWgs84 matches server validation bounds and zero sentinel`() {
        assertTrue(MediaIdParser.isValidWgs84(31.2304, 121.4737))
        assertTrue(MediaIdParser.isValidWgs84(-33.8688, 151.2093))
        assertTrue(MediaIdParser.isValidWgs84(90.0, -180.0))

        assertFalse(MediaIdParser.isValidWgs84(0.0, 0.0))
        assertFalse(MediaIdParser.isValidWgs84(1e-8, -1e-8))
        assertFalse(MediaIdParser.isValidWgs84(90.001, 120.0))
        assertFalse(MediaIdParser.isValidWgs84(-90.001, 120.0))
        assertFalse(MediaIdParser.isValidWgs84(30.0, 180.001))
        assertFalse(MediaIdParser.isValidWgs84(30.0, -180.001))
        assertFalse(MediaIdParser.isValidWgs84(Double.NaN, 120.0))
        assertFalse(MediaIdParser.isValidWgs84(30.0, Double.POSITIVE_INFINITY))
    }

    @Test
    fun `pickUniqueCandidate only accepts single distinct id`() {
        assertNull(MediaIdParser.pickUniqueCandidate(emptyList()))
        assertEquals(1000215561L, MediaIdParser.pickUniqueCandidate(listOf(1000215561L)))
        assertEquals(1000215561L, MediaIdParser.pickUniqueCandidate(listOf(1000215561L, 1000215561L)))
        assertNull(MediaIdParser.pickUniqueCandidate(listOf(1000215561L, 1000215562L)))
    }
}
