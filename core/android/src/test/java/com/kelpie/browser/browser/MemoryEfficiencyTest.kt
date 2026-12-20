package com.kelpie.browser.browser

import com.kelpie.browser.handlers.ConsoleHandler
import com.kelpie.browser.handlers.WebSocketHandler
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class MemoryEfficiencyTest {
    @Test
    fun boundedBodyPreservesUtf8Boundaries() {
        val prefix = "a".repeat(16_383)
        val euro = "$prefix\u20ACtail"
        val euroResult = NetworkTrafficStore.boundedBody(euro)
        assertEquals(prefix, euroResult)
        assertTrue(euroResult!!.toByteArray(Charsets.UTF_8).size <= 16_384)

        val emoji = "${"b".repeat(16_382)}\uD83D\uDE80tail"
        val emojiResult = NetworkTrafficStore.boundedBody(emoji)
        assertEquals("b".repeat(16_382), emojiResult)
        assertTrue(emojiResult!!.toByteArray(Charsets.UTF_8).size <= 16_384)
    }

    @Test
    fun browserDiagnosticsEnforcesMobileCapsAndTrimMemory() {
        val diagnostics = BrowserDiagnostics()
        for (i in 0 until 1200) {
            diagnostics.recordConsole(mapOf("level" to "log", "text" to "msg-$i"))
        }
        assertEquals(1000, diagnostics.snapshotConsole().size)

        for (i in 0 until 700) {
            diagnostics.recordNetwork(JSONObject(mapOf("type" to "fetch", "url" to "https://fixture.invalid/$i")))
        }
        assertEquals(500, diagnostics.snapshotNetwork().size)

        diagnostics.trimMemory()
        assertEquals(200, diagnostics.snapshotConsole().size)
        assertEquals(100, diagnostics.snapshotNetwork().size)

        diagnostics.clearAll()
        assertEquals(0, diagnostics.snapshotConsole().size)
        assertEquals(0, diagnostics.snapshotNetwork().size)
    }

    @Test
    fun jsBridgesIncludeStreamingAndBufferCaps() {
        assertTrue(JsBridge.BRIDGE_SCRIPT.contains("shouldCaptureBody"))
        assertTrue(JsBridge.BRIDGE_SCRIPT.contains("readBoundedText"))
        assertTrue(JsBridge.BRIDGE_SCRIPT.contains("self._mltv = null"))
        assertTrue(ConsoleHandler.BRIDGE_SCRIPT.contains("MAX_TEXT = 8192"))
        assertTrue(ConsoleHandler.BRIDGE_SCRIPT.contains("MAX_STACK = 4096"))
        assertTrue(WebSocketHandler.BRIDGE_SCRIPT.contains("MAX_CONNECTIONS = 40"))
        assertTrue(WebSocketHandler.BRIDGE_SCRIPT.contains("CLOSED_MESSAGE_KEEP = 10"))
    }
}
