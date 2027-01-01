package com.kelpie.browser.browser

import android.webkit.WebSettings
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.webkit.UserAgentMetadata
import androidx.webkit.WebSettingsCompat
import androidx.webkit.WebViewFeature

/** Belongs to a tab, not a WebView. Apply again before restoring a dormant document. */
internal class TabCompatibility {
    private data class Settings(
        val userAgent: String,
        val metadata: UserAgentMetadata?,
    )

    private var original: Settings? = null
    private var override: Settings? = null
    private var profile: Map<*, *>? by mutableStateOf(null)

    val enabled: Boolean get() = profile != null

    fun status(tabId: String): Map<String, Any?> {
        val applied =
            buildList {
                if (enabled) add("userAgent")
                if (override?.metadata != null) add("userAgentMetadata")
            }
        return buildMap {
            put("tabId", tabId)
            put("enabled", enabled)
            put("applied", applied)
            profile?.let { put("profile", it) }
        }
    }

    fun restore(settings: WebSettings) {
        val selected = override ?: return
        original = read(settings)
        apply(settings, selected)
    }

    fun update(
        settings: WebSettings,
        capture: Map<String, Any?>?,
    ) {
        if (capture == null && !enabled) return
        val params = capture?.get("overrides") as? Map<*, *>
        val next =
            params?.let {
                Settings(it["userAgent"] as String, metadata(it["userAgentMetadata"] as? Map<*, *>))
            }
        val before = read(settings)
        val baseline = original ?: before
        val selected = next ?: baseline
        try {
            apply(settings, selected, if (override?.metadata != null) baseline.metadata else null)
        } catch (error: RuntimeException) {
            apply(settings, before)
            throw error
        }
        original = if (next == null) null else baseline
        override = next
        profile = capture?.get("profile") as? Map<*, *>
    }

    private fun read(settings: WebSettings): Settings =
        Settings(
            settings.userAgentString,
            if (WebViewFeature.isFeatureSupported(WebViewFeature.USER_AGENT_METADATA)) {
                WebSettingsCompat.getUserAgentMetadata(settings)
            } else {
                null
            },
        )

    private fun apply(
        settings: WebSettings,
        selected: Settings,
        resetMetadata: UserAgentMetadata? = null,
    ) {
        settings.userAgentString = selected.userAgent
        val data = selected.metadata ?: resetMetadata
        if (data != null && WebViewFeature.isFeatureSupported(WebViewFeature.USER_AGENT_METADATA)) {
            WebSettingsCompat.setUserAgentMetadata(settings, data)
        }
    }

    private fun metadata(data: Map<*, *>?): UserAgentMetadata? {
        if (data == null || !WebViewFeature.isFeatureSupported(WebViewFeature.USER_AGENT_METADATA)) return null
        val builder =
            UserAgentMetadata
                .Builder()
                .setBrandVersionList(brands(data))
                .setMobile(data["mobile"] == true)
                .setPlatform(data["platform"] as String)
                .setPlatformVersion(data["platformVersion"] as String)
                .setModel(data["model"] as String)
                .setArchitecture(data["architecture"] as String)
                .setWow64(data["wow64"] == true)
        (data["bitness"] as? String)?.toIntOrNull()?.let { builder.setBitness(it) }
        (data["fullVersion"] as? String)?.let { builder.setFullVersion(it) }
        val factors = (data["formFactors"] as? List<*>)?.filterIsInstance<String>().orEmpty()
        if (factors.isNotEmpty() && WebViewFeature.isFeatureSupported(WebViewFeature.USER_AGENT_METADATA_FORM_FACTORS)) {
            builder.setFormFactors(factors)
        }
        return builder.build()
    }

    private fun brands(data: Map<*, *>): List<UserAgentMetadata.BrandVersion> {
        val full = (data["fullVersionList"] as? List<*>)?.filterIsInstance<Map<*, *>>().orEmpty()
        return (data["brands"] as List<*>).filterIsInstance<Map<*, *>>().map { item ->
            val brand = item["brand"] as String
            val major = item["version"] as String
            val version = full.firstOrNull { it["brand"] == brand }?.get("version") as? String
            UserAgentMetadata.BrandVersion
                .Builder()
                .setBrand(brand)
                .setMajorVersion(major)
                .setFullVersion(version ?: major)
                .build()
        }
    }
}
