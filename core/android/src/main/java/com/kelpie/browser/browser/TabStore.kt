package com.kelpie.browser.browser

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.os.SystemClock
import android.util.LruCache
import android.view.ViewGroup
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.ComponentActivity
import com.kelpie.browser.connect.NessieConnection
import com.kelpie.browser.handlers.HandlerContext
import com.kelpie.browser.handlers.WebSocketHandler
import com.kelpie.browser.kelpieActivity
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/**
 * Manages the set of open browser tabs. Lazily materializes WebViews for
 * dormant restored tabs and start-page tabs, and delegates background
 * hibernation to [TabMemoryManager].
 */
class TabStore(
    internal val context: Context,
    internal val handlerContext: HandlerContext,
    private val browserState: BrowserState,
) {
    private val previewSampler = context.kelpieActivity()?.window?.let(::ChromeSampler)
    internal val externalApps = context.kelpieActivity()?.let(::ExternalAppPrompt)
    internal val popupPresenter =
        context.kelpieActivity()?.let { activity ->
            WebPopupPresenter(activity, externalApps, handlerContext) { partition, result ->
                openPageTab(partition, result)
            }
        }
    internal val fileChooser = (context.kelpieActivity() as? ComponentActivity)?.let(::WebFileChooser)
    internal val microphonePermission =
        (context.kelpieActivity() as? ComponentActivity)?.let { activity ->
            WebMicrophonePermission(activity) { activeTab?.liveWebView === it && it.isShown }
        }

    private val previewCache =
        object : LruCache<String, Bitmap>(MAX_PREVIEW_CACHE_BYTES) {
            override fun sizeOf(
                key: String,
                value: Bitmap,
            ): Int = value.allocationByteCount.coerceAtLeast(1)

            override fun entryRemoved(
                evicted: Boolean,
                key: String,
                oldValue: Bitmap,
                newValue: Bitmap?,
            ) {
                if (evicted && oldValue !== newValue) {
                    _tabs.value.firstOrNull { it.id == key }?.let { tab ->
                        if (tab.preview === oldValue) tab.preview = null
                    }
                }
            }
        }

    internal val memoryManager = TabMemoryManager(this)

    fun captureActivePreview() {
        val tab = activeTab ?: return
        val wv = tab.liveWebView ?: return
        if (tab.isStartPage) return
        val url = tab.currentUrl
        previewSampler?.capture(wv) { preview ->
            if (preview != null) {
                if (_tabs.value.any { it === tab } && tab.currentUrl == url) {
                    previewCache.put(tab.id, preview)
                    tab.preview = preview
                } else {
                    preview.recycle()
                }
            }
        }
    }

    fun discardPreviews() {
        previewCache.evictAll()
        _tabs.value.forEach { it.preview = null }
    }

    private val _tabs = MutableStateFlow<List<BrowserTab>>(emptyList())
    val tabs: StateFlow<List<BrowserTab>> = _tabs

    private val _activeTabId = MutableStateFlow<String?>(null)
    val activeTabId: StateFlow<String?> = _activeTabId

    val activeTab: BrowserTab?
        get() = _tabs.value.firstOrNull { it.id == _activeTabId.value }

    fun findControllableTab(id: String): BrowserTab? = _tabs.value.firstOrNull { it.id == id } ?: popupPresenter?.findById(id)?.tab

    fun findControllableTabByWebView(view: WebView): BrowserTab? = _tabs.value.firstOrNull { it.liveWebView === view } ?: popupPresenter?.findByWebView(view)?.tab

    fun allControllableTabs(): List<BrowserTab> = _tabs.value + popupEntries().map { it.tab }

    fun allControllableTabIds(): Set<String> = allControllableTabs().mapTo(mutableSetOf()) { it.id }

    fun popupEntries(): List<PopupTabEntry> = popupPresenter?.entries().orEmpty()

    fun focusPopup(id: String): Boolean = popupPresenter?.focus(id) == true

    fun closePopup(id: String): Boolean = popupPresenter?.close(id) == true

    fun closePopupsInPartition(partition: String): Int = popupPresenter?.closeInPartition(partition) ?: 0

    init {
        val session = SessionStore.load(context)
        if (session != null) {
            val restoredTabs = restoredTabs(session.tabs)
            if (restoredTabs.isNotEmpty()) {
                _tabs.value = restoredTabs
                val activeRecord = session.tabs.getOrNull(session.activeIndex)
                val selected =
                    restoredTabs.firstOrNull {
                        activeRecord != null && it.currentUrl == activeRecord.url && it.partition == activeRecord.partition
                    } ?: restoredTabs.first()
                _activeTabId.value = selected.id
                selected.lastActiveAtMs = SystemClock.elapsedRealtime()
                selected.ensureWebView()
            }
        }
        if (_tabs.value.isEmpty()) {
            val showStartPage =
                !context
                    .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .getBoolean(KEY_HIDE_WELCOME, false)
            val tab = createLazyTab(isStartPage = showStartPage)
            _tabs.value = listOf(tab)
            _activeTabId.value = tab.id
            if (!showStartPage) {
                tab.currentUrl = HomeStore.url
                tab.webView.loadUrl(HomeStore.url)
            }
        }
        memoryManager.start()
    }

    fun addTab(
        url: String? = null,
        partition: String? = null,
        name: String? = null,
        select: Boolean = true,
    ): BrowserTab {
        val profile = partition?.let { PartitionRegistry.resolve(it) }
        if (select) {
            NessieConnection.personChangedTab()
            activeTab?.liveWebView?.let { microphonePermission?.cancel(it) }
            captureActivePreview()
            activeTab?.let { previous ->
                previous.lastActiveAtMs = SystemClock.elapsedRealtime()
                previous.suspendForBackground()
            }
        }
        val tab = createLazyTab(isStartPage = url == null, partition = partition, profile = profile, name = name)
        _tabs.value = _tabs.value + tab
        if (select) {
            _activeTabId.value = tab.id
            tab.lastActiveAtMs = SystemClock.elapsedRealtime()
        }
        if (url != null) {
            tab.isStartPage = false
            tab.currentUrl = url
            tab.webView.loadUrl(url)
            if (!select) tab.suspendForBackground()
        }
        persistSession()
        return tab
    }

    /**
     * Hosts a page's new-window context as a selected tab. Chromium loads the request into the
     * transported WebView and keeps the opener relationship it chose (none for `noopener`). An
     * unavailable partition opens nothing rather than falling back to the default store.
     */
    internal fun openPageTab(
        partition: String?,
        result: android.os.Message,
    ): Boolean {
        val transport = result.obj as? WebView.WebViewTransport ?: return false
        val profile =
            try {
                partition?.let { PartitionRegistry.resolve(it, restoring = true) }
            } catch (_: PartitionRegistry.Failure) {
                return false
            }
        NessieConnection.personChangedTab()
        activeTab?.liveWebView?.let { microphonePermission?.cancel(it) }
        captureActivePreview()
        activeTab?.let { previous ->
            previous.lastActiveAtMs = SystemClock.elapsedRealtime()
            previous.suspendForBackground()
        }
        val tab = createLazyTab(isStartPage = false, partition = partition, profile = profile)
        val wv = tab.ensureWebView()
        _tabs.value = _tabs.value + tab
        _activeTabId.value = tab.id
        tab.lastActiveAtMs = SystemClock.elapsedRealtime()
        persistSession()
        transport.webView = wv
        result.sendToTarget()
        return true
    }

    fun closeTab(id: String) {
        if (id == _activeTabId.value) {
            NessieConnection.personChangedTab()
        }
        previewCache.remove(id)
        val index = _tabs.value.indexOfFirst { it.id == id }
        if (index < 0) return

        if (_tabs.value.size == 1) {
            val replacement = createLazyTab()
            val currentTab = _tabs.value.first()
            destroyTab(currentTab)
            _tabs.value = listOf(replacement)
            _activeTabId.value = replacement.id
            persistSession()
            return
        }

        val removed = _tabs.value[index]
        _tabs.value = _tabs.value.filterNot { it.id == id }
        destroyTab(removed)
        if (_activeTabId.value == id) {
            val next = _tabs.value[minOf(index, _tabs.value.size - 1)]
            _activeTabId.value = next.id
            next.lastActiveAtMs = SystemClock.elapsedRealtime()
            next.resumeForForeground()
        }
        persistSession()
    }

    fun selectTab(id: String) {
        if (id != _activeTabId.value) {
            NessieConnection.personChangedTab()
        }
        val next = _tabs.value.firstOrNull { it.id == id } ?: return
        if (id != _activeTabId.value) {
            activeTab?.liveWebView?.let { microphonePermission?.cancel(it) }
            captureActivePreview()
            activeTab?.let { previous ->
                previous.lastActiveAtMs = SystemClock.elapsedRealtime()
                previous.suspendForBackground()
            }
        }
        _activeTabId.value = id
        next.lastActiveAtMs = SystemClock.elapsedRealtime()
        next.resumeForForeground()
        persistSession()
    }

    /**
     * Destroys every tab's WebView. Call this from the Activity's onDestroy so per-tab WebView,
     * JavaScript interface, and WebChromeClient references do not leak across Activity recreation.
     */
    fun destroyAllTabs() {
        memoryManager.stop()
        discardPreviews()
        previewSampler?.cancel()
        val snapshot = _tabs.value
        _tabs.value = emptyList()
        _activeTabId.value = null
        snapshot.forEach { destroyTab(it) }
        popupPresenter?.closeAll()
        fileChooser?.close()
        microphonePermission?.close()
    }

    private fun createLazyTab(
        isStartPage: Boolean = true,
        partition: String? = null,
        profile: String? = null,
        name: String? = null,
        initialUrl: String = "",
    ): BrowserTab =
        BrowserTab(
            partition = partition,
            name = name,
            isStartPage = isStartPage,
            initialUrl = initialUrl,
        ) { tab -> buildConfiguredWebView(tab, profile) }

    @SuppressLint("SetJavaScriptEnabled")
    private fun buildConfiguredWebView(
        tab: BrowserTab,
        profile: String?,
    ): WebView {
        val webView =
            WebView(context).apply {
                PartitionRegistry.bind(this, profile)
                settings.javaScriptEnabled = true
                settings.domStorageEnabled = true
                settings.loadWithOverviewMode = true
                settings.useWideViewPort = true
                settings.setSupportMultipleWindows(true)
                settings.javaScriptCanOpenWindowsAutomatically = true
                settings.mediaPlaybackRequiresUserGesture = false
                BrowserUserAgent.applyTo(settings)
                WebSocketHandler.installBridge(this)
            }
        webView.addJavascriptInterface(JsBridge(handlerContext, tab.diagnostics), JS_BRIDGE_NAME)
        installTabWebViewClients(webView, tab, this, browserState, handlerContext)
        return webView
    }

    private fun destroyTab(tab: BrowserTab) {
        tab.preview = null
        handlerContext.dialogState.dismissPending(tab.id)
        val webView = tab.detachForHibernation(preserveState = false) ?: return
        teardownWebView(webView)
    }

    internal fun teardownWebView(webView: WebView) {
        (webView.parent as? ViewGroup)?.removeView(webView)
        webView.stopLoading()
        webView.onPause()
        webView.setDownloadListener(null)
        webView.setOnTouchListener(null)
        webView.setOnScrollChangeListener(null)
        webView.webChromeClient = null
        webView.webViewClient = WebViewClient()
        popupPresenter?.closeFor(webView)
        fileChooser?.cancel(webView)
        microphonePermission?.cancel(webView)
        try {
            webView.removeJavascriptInterface(JS_BRIDGE_NAME)
        } catch (_: Exception) {
        }
        try {
            webView.loadUrl("about:blank")
            webView.clearHistory()
            webView.removeAllViews()
        } catch (_: Exception) {
        }
        webView.destroy()
        handlerContext.browserRetirement.retireTarget(webView)
        if (handlerContext.webView === webView) handlerContext.webView = null
        if (browserState.webView === webView) browserState.webView = null
    }

    private fun restoredTabs(records: List<SessionStore.TabRecord>): List<BrowserTab> =
        records.mapNotNull { record ->
            try {
                val profile = record.partition?.let { PartitionRegistry.resolve(it, restoring = true) }
                createLazyTab(
                    isStartPage = false,
                    partition = record.partition,
                    profile = profile,
                    name = record.name,
                    initialUrl = record.url,
                )
            } catch (failure: PartitionRegistry.Failure) {
                android.util.Log.w("TabStore", "Skipped unavailable isolated tab: ${failure.code}")
                null
            }
        }

    fun persistSession() {
        SessionStore.save(context, _tabs.value, _activeTabId.value)
    }

    companion object {
        private const val PREFS_NAME = "kelpie_prefs"
        private const val KEY_HIDE_WELCOME = "hide_welcome_card"
        internal const val JS_BRIDGE_NAME = "KelpieBridge"
        private const val MAX_PREVIEW_CACHE_BYTES = 6 * 1024 * 1024
    }
}
