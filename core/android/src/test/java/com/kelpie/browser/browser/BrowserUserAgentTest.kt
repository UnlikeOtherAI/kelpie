package com.kelpie.browser.browser

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BrowserUserAgentTest {
    @Test
    fun validatesCustomHeaderValues() {
        assertTrue(BrowserUserAgent.isValid(""))
        assertTrue(BrowserUserAgent.isValid("Example/1.2 (integration test)"))
        assertFalse(BrowserUserAgent.isValid("Example/1.2\r\nInjected: true"))
        assertFalse(BrowserUserAgent.isValid(" Example/1.2"))
        assertFalse(BrowserUserAgent.isValid("Example/1.2 "))
        assertFalse(BrowserUserAgent.isValid("Example/1.2 ☃"))
    }
}
