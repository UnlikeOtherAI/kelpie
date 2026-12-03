package com.kelpie.browser.browser

import android.annotation.SuppressLint
import android.content.Context
import android.webkit.WebView
import androidx.activity.ComponentActivity
import com.kelpie.browser.handlers.HandlerContext
import com.kelpie.browser.handlers.WebSocketHandler
import com.kelpie.browser.kelpieActivity
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/** Manages the set of open browser tabs. Creates configured WebViews for new tabs. */
class TabStore(
    private val context: Context,
    private val handlerContext: HandlerContext,
    private val browserState: BrowserState,
) {
    private val previewSampler = context.kelpieActivity()?.window?.let(::ChromeSampler)
    internal val externalApps = context.kelpieActivity()?.let(::ExternalAppPrompt)
    internal val popupPresenter =
        context.kelpieActivity()?.let { activity ->
            WebPopupPresenter(activity, externalApps) { partition, result -> openPageTab(partition, result) }
        }
    internal val fileChooser = (context.kelpieActivity() as? ComponentActivity)?.let(::WebFileChooser)
    internal val microphonePermission =
        (context.kelpieActivity() as? ComponentActivity)?.let { activity ->
            WebMicrophonePermission(activity) { activeTab?.webView === it && it.isShown }
        }
    private val previewTabs = mutableListOf<String>()

    fun captureActivePreview() {
        val tab = activeTab ?: return
        if (tab.isStartPage) return
        previewTabs.remove(tab.id)
        previewTabs.add(tab.id)
        while (previewTabs.size > 12) {
            val oldest = previewTabs.removeAt(0)
            _tabs.value.firstOrNull { it.id == oldest }?.preview = null
        }
        val url = tab.currentUrl
        previewSampler?.capture(tab.webView) { preview ->
            if (_tabs.value.any { it === tab } && tab.currentUrl == url && tab.id in previewTabs) tab.preview = preview
        }
    }

    fun discardPreviews() {
        previewTabs.clear()
        _tabs.value.forEach { it.preview = null }
    }

    private val _tabs = MutableStateFlow<List<BrowserTab>>(emptyList())
    val tabs: StateFlow<List<BrowserTab>> = _tabs

    private val _activeTabId = MutableStateFlow<String?>(null)
    val activeTabId: StateFlow<String?> = _activeTabId

    val activeTab: BrowserTab?
        get() = _tabs.value.firstOrNull { it.id == _activeTabId.value }

    init {
        val session = SessionStore.load(context)
        if (session != null) {
            val restoredTabs = restoredTabs(session.tabs)
            if (restoredTabs.isNotEmpty()) {
                _tabs.value = restoredTabs
                val activeRecord = session.tabs.getOrNull(session.activeIndex)
                _activeTabId.value = restoredTabs.firstOrNull { activeRecord != null && it.currentUrl == activeRecord.url && it.partition == activeRecord.partition }?.id
                    ?: restoredTabs.first().id
            }
        }
        if (_tabs.value.isEmpty()) {
            val showStartPage =
                !context
                    .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .getBoolean(KEY_HIDE_WELCOME, false)
            val tab = createTab(isStartPage = showStartPage)
            _tabs.value = listOf(tab)
            _activeTabId.value = tab.id
            if (!showStartPage) {
                tab.webView.loadUrl(HomeStore.url)
            }
        }
    }

    fun addTab(
        url: String? = null,
        partition: String? = null,
        name: String? = null,
        select: Boolean = true,
    ): BrowserTab {
        val profile = partition?.let { PartitionRegistry.resolve(it) }
        if (select) {
            com.kelpie.browser.connect.NessieConnection.personChangedTab()
            activeTab?.webView?.let { microphonePermission?.cancel(it) }
            captureActivePreview()
        }
        val tab = createTab(partition = partition, profile = profile, name = name)
        _tabs.value = _tabs.value + tab
        if (select) {
            _activeTabId.value = tab.id
        } else {
            activeTab?.webView?.let { visible ->
                tab.webView.measure(
                    android.view.View.MeasureSpec.makeMeasureSpec(visible.width, android.view.View.MeasureSpec.EXACTLY),
                    android.view.View.MeasureSpec.makeMeasureSpec(visible.height, android.view.View.MeasureSpec.EXACTLY),
                )
                tab.webView.layout(0, 0, visible.width, visible.height)
            }
        }
        if (url != null) {
            tab.isStartPage = false
            tab.currentUrl = url
            tab.webView.loadUrl(url)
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
        com.kelpie.browser.connect.NessieConnection
            .personChangedTab()
        activeTab?.webView?.let { microphonePermission?.cancel(it) }
        captureActivePreview()
        val tab = createTab(isStartPage = false, partition = partition, profile = profile)
        _tabs.value = _tabs.value + tab
        _activeTabId.value = tab.id
        persistSession()
        transport.webView = tab.webView
        result.sendToTarget()
        return true
    }

    fun closeTab(id: String) {
        if (id == _activeTabId.value) {
            com.kelpie.browser.connect.NessieConnection
                .personChangedTab()
        }
        previewTabs.remove(id)
        val index = _tabs.value.indexOfFirst { it.id == id }
        if (index < 0) return

        if (_tabs.value.size == 1) {
            val replacement = createTab()
            val currentTab = _tabs.value.first()
            destroyWebView(currentTab.webView)
            _tabs.value = listOf(replacement)
            _activeTabId.value = replacement.id
            persistSession()
            return
        }

        val removed = _tabs.value[index]
        _tabs.value = _tabs.value.filterNot { it.id == id }
        destroyWebView(removed.webView)
        if (_activeTabId.value == id) {
            _activeTabId.value = _tabs.value[minOf(index, _tabs.value.size - 1)].id
        }
        persistSession()
    }

    fun selectTab(id: String) {
        if (id != _activeTabId.value) {
            com.kelpie.browser.connect.NessieConnection
                .personChangedTab()
        }
        if (_tabs.value.any { it.id == id }) {
            if (id != _activeTabId.value) {
                activeTab?.webView?.let { microphonePermission?.cancel(it) }
                captureActivePreview()
            }
            _activeTabId.value = id
            persistSession()
        }
    }

    /**
     * Destroys every tab's WebView. Call this from the Activity's onDestroy so per-tab WebView,
     * JavaScript interface, and WebChromeClient references do not leak across Activity recreation.
     */
    fun destroyAllTabs() {
        discardPreviews()
        previewSampler?.cancel()
        val snapshot = _tabs.value
        _tabs.value = emptyList()
        _activeTabId.value = null
        snapshot.forEach { destroyWebView(it.webView) }
        fileChooser?.close()
        microphonePermission?.close()
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun createTab(
        isStartPage: Boolean = true,
        partition: String? = null,
        profile: String? = null,
        name: String? = null,
    ): BrowserTab {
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
                settings.userAgentString = BROWSER_USER_AGENT
                WebSocketHandler.installBridge(this)
            }
        val tab = BrowserTab(webView = webView, isStartPage = isStartPage, partition = partition, name = name)
        webView.addJavascriptInterface(JsBridge(handlerContext, tab.diagnostics), JS_BRIDGE_NAME)
        installTabWebViewClients(webView, tab, this, browserState, handlerContext)
        return tab
    }

    private fun destroyWebView(webView: WebView) {
        popupPresenter?.closeFor(webView)
        fileChooser?.cancel(webView)
        microphonePermission?.cancel(webView)
        try {
            webView.removeJavascriptInterface(JS_BRIDGE_NAME)
        } catch (_: Exception) {
        }
        webView.destroy()
        handlerContext.browserRetirement.retireTarget(webView)
    }

    private fun restoredTabs(records: List<SessionStore.TabRecord>): List<BrowserTab> =
        records.mapNotNull { record ->
            try {
                val profile = record.partition?.let { PartitionRegistry.resolve(it, restoring = true) }
                createTab(isStartPage = false, partition = record.partition, profile = profile, name = record.name).also {
                    it.currentUrl = record.url
                    it.webView.loadUrl(record.url)
                }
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
        private const val JS_BRIDGE_NAME = "KelpieBridge"
    }
}
