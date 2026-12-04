package cn.iepose.lovespace.love_space

import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class FgsLocationRecoveryTest {
    @Test
    fun onlyResumeCanReachCollector() {
        var calls = 0
        val handler = FgsLocationRecovery.handler { calls++; false }
        val result = RecordingResult()
        handler.onMethodCall(MethodCall("toggle", true), result)
        handler.onMethodCall(MethodCall("status", null), result)
        assertEquals(0, calls)
        assertEquals(2, result.unimplemented)
        handler.onMethodCall(MethodCall("ensureResumed", null), result)
        assertEquals(1, calls)
        assertEquals(listOf(false), result.values)
    }

    @Test
    fun reportsSuccessfulResume() {
        val result = RecordingResult()
        FgsLocationRecovery.handler { true }
            .onMethodCall(MethodCall("ensureResumed", null), result)
        assertTrue(result.values.single() == true)
    }

    private class RecordingResult : MethodChannel.Result {
        var unimplemented = 0
        val values = mutableListOf<Any?>()
        override fun success(result: Any?) { values.add(result) }
        override fun notImplemented() { unimplemented++ }
        override fun error(code: String, message: String?, details: Any?) = error(code)
    }
}
