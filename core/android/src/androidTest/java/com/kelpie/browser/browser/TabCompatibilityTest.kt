package com.kelpie.browser.browser

import android.webkit.WebView
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import androidx.webkit.WebSettingsCompat
import androidx.webkit.WebViewFeature
import com.kelpie.browser.ai.openai.OpenAIJson
import com.kelpie.browser.nativecore.BrowserGatewayNative
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.io.File
import java.util.UUID

@RunWith(AndroidJUnit4::class)
class TabCompatibilityTest {
    @Test
    fun capturesRealWebViewHeadersThroughTheNativeListener() {
        val test = InstrumentationRegistry.getInstrumentation()
        val cache = File(test.targetContext.cacheDir, "compatibility-${UUID.randomUUID()}.json")
        lateinit var view: WebView
        test.runOnMainSync {
            view = WebView(test.targetContext)
            view.settings.userAgentString = "WebViewCapture/1.0"
        }
        try {
            val result =
                BrowserGatewayNative.captureCompatibility(cache.path, false) { url ->
                    check(url.startsWith("http://127.0.0.1:"))
                    test.runOnMainSync { view.loadUrl(url) }
                    true
                }
            val captured = OpenAIJson.toMap(requireNotNull(OpenAIJson.parseObjectOrNull(requireNotNull(result))))
            assertEquals(false, captured["cached"])
            val profile = captured["profile"] as Map<*, *>
            assertEquals("WebViewCapture/1.0", (profile["headers"] as Map<*, *>)["user-agent"])
            val reused = BrowserGatewayNative.captureCompatibility(cache.path, false) { false }
            val cached = OpenAIJson.toMap(requireNotNull(OpenAIJson.parseObjectOrNull(requireNotNull(reused))))
            assertEquals(true, cached["cached"])
            assertEquals(profile, cached["profile"])
        } finally {
            test.runOnMainSync { view.destroy() }
            cache.delete()
        }
    }

    @Test
    fun compatibilityIsLocalToOneWebViewAndSurvivesRecreation() {
        val test = InstrumentationRegistry.getInstrumentation()
        test.runOnMainSync {
            val first = WebView(test.targetContext)
            val second = WebView(test.targetContext)
            val replacement = WebView(test.targetContext)
            try {
                val normal = second.settings.userAgentString
                val mode = TabCompatibility()
                first.settings.userAgentString = "Prior/1"
                replacement.settings.userAgentString = "Prior/1"
                mode.update(first.settings, capture("Browser/1"))
                assertTrue(mode.enabled)
                assertEquals("Browser/1", first.settings.userAgentString)
                assertEquals(normal, second.settings.userAgentString)
                if (WebViewFeature.isFeatureSupported(WebViewFeature.USER_AGENT_METADATA)) {
                    val metadata = WebSettingsCompat.getUserAgentMetadata(first.settings)
                    assertEquals("Test OS", metadata.platform)
                    assertEquals("Browser", metadata.brandVersionList.first().brand)
                }
                mode.update(first.settings, capture("Browser/2"))
                mode.restore(replacement.settings)
                assertEquals("Browser/2", replacement.settings.userAgentString)
                mode.update(replacement.settings, null)
                assertEquals("Prior/1", replacement.settings.userAgentString)
                assertFalse(mode.enabled)
                assertFalse(mode.status("test").containsKey("profile"))
            } finally {
                first.destroy()
                second.destroy()
                replacement.destroy()
            }
        }
    }

    private fun capture(agent: String): Map<String, Any?> {
        val metadata =
            mapOf(
                "brands" to listOf(mapOf("brand" to "Browser", "version" to "2")),
                "platform" to "Test OS",
                "platformVersion" to "10",
                "model" to "Phone",
                "architecture" to "arm",
                "mobile" to true,
            )
        return mapOf(
            "profile" to mapOf("headers" to mapOf("user-agent" to agent)),
            "overrides" to mapOf("userAgent" to agent, "userAgentMetadata" to metadata),
        )
    }
}
