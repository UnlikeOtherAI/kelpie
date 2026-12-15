package com.kelpie.browser.browser

import android.graphics.Bitmap
import android.webkit.WebView
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.util.UUID

/** A single browser tab. Owns a WebView and tracks its page state. */
class BrowserTab(
    val id: String = UUID.randomUUID().toString(),
    val webView: WebView,
    val partition: String? = null,
    val name: String? = null,
    isStartPage: Boolean = true,
) {
    /** True only while the tab shows the start page; any document load ends it. */
    var isStartPage: Boolean by mutableStateOf(isStartPage)
    var currentUrl: String by mutableStateOf("")
    internal val diagnostics = BrowserDiagnostics()

    var documentVersion: String = UUID.randomUUID().toString()
    var remoteNavigationLease: com.kelpie.browser.connect.ConnectNavigationLease? = null
    var pageTitle: String by mutableStateOf("")
    var isLoading: Boolean by mutableStateOf(false)
    var chromeColor: Int by mutableStateOf(-1)
    var preview: Bitmap? by mutableStateOf(null)
    var certificateWarning: CertificateWarning? by mutableStateOf(null)

    @Volatile
    var pendingNavigationUrl: String? = null

    fun proceedPastCertificateWarning(): String? {
        val warning = certificateWarning ?: return null
        CertificateTrustStore.allow(
            partition = partition,
            host = warning.host,
            port = warning.port,
            fingerprint = warning.fingerprint,
        )
        certificateWarning = null
        diagnostics.navigationError = null
        pendingNavigationUrl = warning.url
        isStartPage = false
        isLoading = true
        webView.loadUrl(warning.url)
        return warning.url
    }

    fun cancelCertificateWarning() {
        certificateWarning = null
    }

    private var lastHistoryUrl: String = ""
    private var lastHistoryTitle: String = ""
    private var lastObservedHistoryClearGeneration: Int = HistoryStore.clearGeneration

    fun recordHistoryIfNeeded(url: String) {
        syncHistoryTrackingIfNeeded()
        val trimmedUrl = url.trim()
        if (trimmedUrl.isEmpty() || trimmedUrl == lastHistoryUrl) {
            return
        }

        lastHistoryUrl = trimmedUrl
        lastHistoryTitle = pageTitle.trim()
        HistoryStore.record(trimmedUrl, pageTitle)
    }

    fun updateHistoryTitleIfNeeded(title: String) {
        syncHistoryTrackingIfNeeded()
        val trimmedUrl = currentUrl.trim()
        val trimmedTitle = title.trim()
        if (trimmedUrl.isEmpty() || trimmedTitle.isEmpty()) {
            return
        }
        if (trimmedUrl != lastHistoryUrl || trimmedTitle == lastHistoryTitle) {
            return
        }

        lastHistoryTitle = trimmedTitle
        HistoryStore.updateLatestTitle(trimmedUrl, trimmedTitle)
    }

    private fun syncHistoryTrackingIfNeeded() {
        val currentGeneration = HistoryStore.clearGeneration
        if (currentGeneration == lastObservedHistoryClearGeneration) {
            return
        }
        lastObservedHistoryClearGeneration = currentGeneration
        lastHistoryUrl = ""
        lastHistoryTitle = ""
    }
}
