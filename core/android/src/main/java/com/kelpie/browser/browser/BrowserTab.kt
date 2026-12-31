package com.kelpie.browser.browser

import android.graphics.Bitmap
import android.os.Bundle
import android.os.Parcel
import android.os.SystemClock
import android.view.View
import android.webkit.WebView
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import java.util.UUID

/**
 * A single browser tab. Lazily owns a [WebView] so dormant restored tabs,
 * unvisited start-page tabs, and hibernated background tabs consume near-zero RAM.
 */
class BrowserTab private constructor(
    val id: String,
    initialWebView: WebView?,
    private val webViewFactory: ((BrowserTab) -> WebView)?,
    val partition: String?,
    val name: String?,
    isStartPage: Boolean,
    initialUrl: String,
) {
    /** Eager constructor used when a WebView already exists (new-window transport, tests). */
    constructor(
        id: String = UUID.randomUUID().toString(),
        webView: WebView,
        partition: String? = null,
        name: String? = null,
        isStartPage: Boolean = true,
    ) : this(
        id = id,
        initialWebView = webView,
        webViewFactory = null,
        partition = partition,
        name = name,
        isStartPage = isStartPage,
        initialUrl = "",
    )

    /** Lazy constructor for start-page tabs and dormant restored session tabs. */
    internal constructor(
        id: String = UUID.randomUUID().toString(),
        partition: String? = null,
        name: String? = null,
        isStartPage: Boolean = true,
        initialUrl: String = "",
        webViewFactory: (BrowserTab) -> WebView,
    ) : this(
        id = id,
        initialWebView = null,
        webViewFactory = webViewFactory,
        partition = partition,
        name = name,
        isStartPage = isStartPage,
        initialUrl = initialUrl,
    )

    var liveWebView: WebView? = initialWebView
        private set

    val hasLiveWebView: Boolean
        get() = liveWebView != null

    var lastActiveAtMs: Long = SystemClock.elapsedRealtime()

    @Volatile
    var lastAgentActivityAtMs: Long? = null

    @Volatile
    var isRestoringFromDormancy: Boolean = false

    internal var savedState: Bundle? = null
    private var pendingRestoreUrl: String? = initialUrl.takeIf { it.isNotEmpty() }

    fun markAgentActivity(nowMs: Long = SystemClock.elapsedRealtime()) {
        lastActiveAtMs = nowMs
        lastAgentActivityAtMs = nowMs
    }

    /** Returns the live WebView, materializing and restoring saved state/URL if dormant. */
    val webView: WebView
        get() = ensureWebView()

    /** True only while the tab shows the start page; any document load ends it. */
    var isStartPage: Boolean by mutableStateOf(isStartPage)
    var currentUrl: String by mutableStateOf(initialUrl)
    internal val diagnostics = BrowserDiagnostics()
    internal val compatibility = TabCompatibility()

    var documentVersion: String = UUID.randomUUID().toString()
    var remoteNavigationLease: com.kelpie.browser.connect.ConnectNavigationLease? = null
    var pageTitle: String by mutableStateOf("")
    var isLoading: Boolean by mutableStateOf(false)
    var chromeColor: Int by mutableStateOf(-1)
    var preview: Bitmap? by mutableStateOf(null)
    var certificateWarning: CertificateWarning? by mutableStateOf(null)

    @Volatile
    var pendingNavigationUrl: String? = null

    fun ensureWebView(): WebView {
        liveWebView?.let { return it }
        val factory = requireNotNull(webViewFactory) { "BrowserTab has neither a live WebView nor a factory" }
        val created = factory(this)
        compatibility.restore(created.settings)
        liveWebView = created
        val state = savedState
        val url = pendingRestoreUrl
        savedState = null
        pendingRestoreUrl = null
        if (state != null) {
            isRestoringFromDormancy = true
            isLoading = true
            val restored = created.restoreState(state)
            if (restored == null && !url.isNullOrEmpty()) {
                created.loadUrl(url)
            } else if (restored == null) {
                isRestoringFromDormancy = false
                isLoading = false
            }
        } else if (!url.isNullOrEmpty()) {
            isRestoringFromDormancy = true
            isLoading = true
            created.loadUrl(url)
        }
        return created
    }

    /** Pause rendering and waive Chromium renderer priority while hidden in the background. */
    fun suspendForBackground() {
        val wv = liveWebView ?: return
        wv.setRendererPriorityPolicy(WebView.RENDERER_PRIORITY_WAIVED, true)
        wv.visibility = View.GONE
        wv.onPause()
    }

    /** Restore renderer priority and resume painting when this tab becomes visible. */
    fun resumeForForeground() {
        val wv = liveWebView ?: return
        wv.setRendererPriorityPolicy(WebView.RENDERER_PRIORITY_IMPORTANT, false)
        wv.visibility = View.VISIBLE
        wv.onResume()
    }

    /**
     * Detaches the live WebView reference for teardown while preserving URL and a
     * bounded WebView state Bundle (<= 256 KB) for instant history/scroll restore.
     */
    internal fun detachForHibernation(preserveState: Boolean): WebView? {
        val wv = liveWebView ?: return null
        if (preserveState && !isStartPage) {
            val liveUrl = wv.url
            if (!liveUrl.isNullOrEmpty() && liveUrl != "about:blank") {
                currentUrl = liveUrl
            }
            pendingRestoreUrl = currentUrl.takeIf { it.isNotEmpty() }
            val bundle = Bundle()
            if (wv.saveState(bundle) != null && bundleByteSize(bundle) <= MAX_SAVED_STATE_BYTES) {
                savedState = bundle
            } else {
                savedState = null
            }
        } else {
            savedState = null
            pendingRestoreUrl = null
        }
        diagnostics.clearAll()
        liveWebView = null
        isLoading = false
        isRestoringFromDormancy = false
        return wv
    }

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

    companion object {
        private const val MAX_SAVED_STATE_BYTES = 256 * 1024

        private fun bundleByteSize(bundle: Bundle): Int {
            val parcel = Parcel.obtain()
            return try {
                bundle.writeToParcel(parcel, 0)
                parcel.dataSize()
            } catch (_: Throwable) {
                Int.MAX_VALUE
            } finally {
                parcel.recycle()
            }
        }
    }
}
