package cn.iepose.lovespace.love_space

import org.junit.Assert.assertEquals
import org.junit.Test

class LocationScheduleMigrationTest {
    @Test fun retiresOnlyTheC2Schedule() {
        val calls = mutableListOf<String>()
        LocationWatchdog.retirePointSchedule(
            cancelAlarm = { calls.add("alarm") },
            cancelWork = { calls.add(it) },
        )
        assertEquals(listOf("alarm", "love-space-loc-sample"), calls)
        assertEquals("cn.iepose.lovespace.love_space.PEER_POINT_SAMPLE", LocationWatchdog.POINT_ALARM)
        assertEquals(0x5053, LocationWatchdog.POINT_ALARM_REQUEST)
    }
}
