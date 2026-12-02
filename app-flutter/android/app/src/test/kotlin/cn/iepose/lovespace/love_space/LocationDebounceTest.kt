package cn.iepose.lovespace.love_space

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure JVM unit tests for C2 [LocationUtils] and [FailureBackoff].
 */
class LocationDebounceTest {

    private val baseLat = 31.2304
    private val baseLng = 121.4737

    @Test
    fun accuracyGate_acceptsUpTo150mAndRejectsWorse() {
        assertTrue(LocationUtils.isValidAccuracy(12.0))
        assertTrue(LocationUtils.isValidAccuracy(150.0))
        assertFalse(LocationUtils.isValidAccuracy(151.0))
        assertFalse(LocationUtils.isValidAccuracy(-1.0))
    }

    @Test
    fun spikeGate_flagsImpossibleJump() {
        val t0 = 1_700_000_000_000L
        // ~11.1 km north in 30 seconds -> ~370 m/s (> 45 m/s)
        assertTrue(LocationUtils.isSpike(baseLat, baseLng, t0, baseLat + 0.1, baseLng, t0 + 30_000L))
        // ~35 m north in 30 seconds -> ~1.16 m/s
        assertFalse(LocationUtils.isSpike(baseLat, baseLng, t0, baseLat + 0.00032, baseLng, t0 + 30_000L))
    }

    @Test
    fun haversine_matchesKnownDegreeSpan() {
        val d = LocationUtils.haversineMeters(30.0, 121.0, 31.0, 121.0)
        assertEquals(111_195.0, d, 400.0)
        assertEquals(0.0, LocationUtils.haversineMeters(baseLat, baseLng, baseLat, baseLng), 1e-6)
    }

    @Test
    fun failureBackoff_stepsThroughSequenceAndResets() {
        val b = FailureBackoff()
        assertEquals(60_000L, b.recordFailure())
        assertEquals(120_000L, b.recordFailure())
        assertEquals(300_000L, b.recordFailure())
        assertEquals(600_000L, b.recordFailure())
        assertEquals(600_000L, b.recordFailure())
        b.recordSuccess()
        assertEquals(0, b.step)
        assertEquals(60_000L, b.recordFailure())
    }
}
