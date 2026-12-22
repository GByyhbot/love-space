package cn.iepose.lovespace.love_space

import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class LocationLifecycleTest {
    private val lock = Any()
    private val posted = mutableListOf<Runnable>()
    private val removed = mutableListOf<Runnable>()
    private var accept = true
    private val check = LocationSourceCheck(
        lock,
        post = { task, delay ->
            assertEquals(32000L, delay)
            posted.add(task)
            accept
        },
        remove = { removed.add(it) },
    )

    @Test fun stopInvalidatesEvenAlreadyDequeuedCallback() {
        check.arm(32000L) { error("stopped session") }
        val old = posted.single()
        check.cancel()
        check.cancel()
        assertSame(old, removed.single())
        old.run()
    }

    @Test fun restartIgnoresPreviousCheckAndConsumesCurrentOnlyOnce() {
        var calls = 0
        check.arm(32000L) { error("stale session") }
        check.cancel()
        check.arm(32000L) {
            assertTrue(Thread.holdsLock(lock))
            calls++
        }
        posted.first().run()
        assertEquals(0, calls)
        posted.last().run()
        posted.last().run()
        assertEquals(1, calls)
    }

    @Test fun rearmRemovesPredecessorAndAllowsReentrantScheduling() {
        var calls = 0
        check.arm(32000L) { error("replaced") }
        check.arm(32000L) { check.arm(32000L) { calls++ } }
        assertSame(posted.first(), removed.single())
        posted.first().run()
        posted.last().run()
        posted.last().run()
        assertEquals(1, calls)
    }

    @Test fun refusedScheduleHoldsNoPendingTask() {
        accept = false
        check.arm(32000L) { error("not scheduled") }
        posted.single().run()
        check.cancel()
        assertTrue(removed.isEmpty())
    }

    @Test fun coordinateConversionMatchesReferencePoint() {
        val (lat, lng) = PeerCoordinates.wgs84ToGcj02(39.908823, 116.39747)
        assertEquals(39.91022649807321, lat, 1e-9)
        assertEquals(116.4037135824225, lng, 1e-9)
    }

    @Test fun coordinatesOutsideConversionBoundsAreUnchanged() {
        for ((lat, lng) in listOf(0.0 to 120.0, 60.0 to 120.0, 30.0 to 72.0, 30.0 to 140.0)) {
            assertEquals(lat to lng, PeerCoordinates.wgs84ToGcj02(lat, lng))
        }
    }
}
