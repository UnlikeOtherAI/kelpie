package com.kelpie.browser.browser

import android.annotation.SuppressLint
import android.app.Activity
import android.app.Dialog
import android.graphics.Bitmap
import android.net.Uri
import android.net.http.SslError
import android.os.Handler
import android.os.Looper
import android.os.Message
import android.view.ViewGroup
import android.webkit.JsPromptResult
import android.webkit.JsResult
import android.webkit.SslErrorHandler
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import android.widget.TextView
import com.kelpie.browser.handlers.ConsoleHandler
import com.kelpie.browser.handlers.HandlerContext
import com.kelpie.browser.handlers.WebSocketHandler
import com.kelpie.browser.network.isLoopbackHost
import java.util.UUID

/** Live website pop-up tracked for MCP/HTTP control without entering the regular tab strip. */
data class PopupTabEntry(
    val tab: BrowserTab,
    val openerTabId: String?,
    val windowId: String,
    val dialog: Dialog,
)

/** Presents the WebView paired with the Chromium opener by WebViewTransport. */
internal class WebPopupPresenter(
    private val activity: Activity,
    private val externalApps: ExternalAppPrompt?,
    private val handlerContext: HandlerContext,
    private val openTab: (partition: String?, result: Message) -> Boolean,
) {
    private data class PopupRecord(
        val opener: WebView,
        val entry: PopupTabEntry,
        val teardown: () -> Unit,
    )

    private val mainHandler = Handler(Looper.getMainLooper())
    private val popups = LinkedHashMap<WebView, PopupRecord>()

    fun hasPopupFor(opener: WebView): Boolean = synchronized(popups) { popups.values.any { it.opener === opener } }

    @SuppressLint("SetJavaScriptEnabled")
    fun open(
        opener: WebView,
        openerTabId: String?,
        partition: String?,
        result: Message,
    ): Boolean {
        val transport = result.obj as? WebView.WebViewTransport ?: return false
        if (activity.isFinishing || activity.isDestroyed || !opener.isShown) return false
        val profile =
            try {
                partition?.let { PartitionRegistry.resolve(it, restoring = true) }
            } catch (_: PartitionRegistry.Failure) {
                return false
            }
        val view = WebView(activity)
        PartitionRegistry.bind(view, profile)
        BrowserDownloads.attach(view)
        view.settings.apply {
            javaScriptEnabled = opener.settings.javaScriptEnabled
            domStorageEnabled = opener.settings.domStorageEnabled
            BrowserUserAgent.applyTo(this)
            javaScriptCanOpenWindowsAutomatically = true
            setSupportMultipleWindows(true)
        }
        WebSocketHandler.installBridge(view)
        val tab = BrowserTab(webView = view, partition = partition, isStartPage = false)
        view.addJavascriptInterface(JsBridge(handlerContext, tab.diagnostics), TabStore.JS_BRIDGE_NAME)
        val dialog = Dialog(activity)
        val origin = TextView(activity).apply { text = "Pop-up" }
        var tornDown = false
        val content = LinearLayout(activity)
        val teardown = {
            if (!tornDown) {
                tornDown = true
                synchronized(popups) {
                    popups.remove(view)
                }
                closeFor(view)
                handlerContext.dialogState.dismissPending(tab.id)
                handlerContext.browserDocumentChanged?.invoke(tab.id)
                content.removeView(view)
                view.stopLoading()
                view.onPause()
                view.setDownloadListener(null)
                view.webChromeClient = null
                view.webViewClient = WebViewClient()
                try {
                    view.removeJavascriptInterface(TabStore.JS_BRIDGE_NAME)
                } catch (_: Exception) {
                }
                try {
                    view.loadUrl("about:blank")
                    view.removeAllViews()
                } catch (_: Exception) {
                }
                view.destroy()
                handlerContext.browserRetirement.retireTarget(view)
            }
        }
        val dismissPopup = {
            try {
                if (dialog.isShowing) {
                    dialog.dismiss()
                }
            } catch (_: IllegalArgumentException) {
            } finally {
                teardown()
            }
        }
        val close =
            Button(activity).apply {
                text = "Close"
                contentDescription = "Close pop-up"
                setOnClickListener { dismissPopup() }
            }
        val bar =
            LinearLayout(activity).apply {
                addView(origin, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
                addView(close)
            }
        content.apply {
            orientation = LinearLayout.VERTICAL
            addView(bar)
            addView(view, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        }
        view.webViewClient = popupWebViewClient(tab, partition, origin)
        view.webChromeClient = popupWebChromeClient(tab, opener, openerTabId, partition, dismissPopup)
        dialog.setContentView(content)
        dialog.setOnDismissListener { teardown() }
        val entry =
            PopupTabEntry(
                tab = tab,
                openerTabId = openerTabId,
                windowId = popupWindowId(tab.id),
                dialog = dialog,
            )
        synchronized(popups) {
            popups[view] = PopupRecord(opener, entry, teardown)
        }
        try {
            dialog.show()
            dialog.window?.setLayout(
                ViewGroup.LayoutParams.MATCH_PARENT,
                (activity.resources.displayMetrics.heightPixels * 0.9).toInt(),
            )
        } catch (error: RuntimeException) {
            teardown()
            throw error
        }
        transport.webView = view
        result.sendToTarget()
        return true
    }

    fun entries(): List<PopupTabEntry> = synchronized(popups) { popups.values.map { it.entry } }

    fun findById(id: String): PopupTabEntry? = synchronized(popups) { popups.values.firstOrNull { it.entry.tab.id == id }?.entry }

    fun findByWebView(view: WebView): PopupTabEntry? = synchronized(popups) { popups[view]?.entry }

    fun focus(id: String): Boolean {
        val entry = findById(id) ?: return false
        if (!entry.dialog.isShowing && !activity.isFinishing && !activity.isDestroyed) {
            entry.dialog.show()
        }
        entry.tab.webView.requestFocus()
        return true
    }

    fun close(id: String): Boolean {
        val record = synchronized(popups) { popups.values.firstOrNull { it.entry.tab.id == id } } ?: return false
        dismissRecord(record)
        return true
    }

    fun closeFor(opener: WebView) {
        val toClose = synchronized(popups) { popups.values.filter { it.opener === opener } }
        toClose.forEach(::dismissRecord)
    }

    fun closeInPartition(partition: String): Int {
        val toClose = synchronized(popups) { popups.values.filter { it.entry.tab.partition == partition } }
        toClose.forEach(::dismissRecord)
        return toClose.size
    }

    fun closeAll() {
        val toClose = synchronized(popups) { popups.values.toList() }
        toClose.forEach(::dismissRecord)
    }

    private fun dismissRecord(record: PopupRecord) {
        try {
            record.entry.dialog.dismiss()
        } finally {
            record.teardown()
        }
    }

    private fun popupWebViewClient(
        tab: BrowserTab,
        partition: String?,
        origin: TextView,
    ): WebViewClient =
        object : WebViewClient() {
            override fun onPageStarted(
                view: WebView,
                url: String,
                favicon: Bitmap?,
            ) {
                externalApps?.documentStarted(view)
                tab.documentVersion = UUID.randomUUID().toString()
                handlerContext.browserDocumentChanged?.invoke(tab.id)
                handlerContext.dialogState.dismissPending(tab.id)
                tab.certificateWarning = null
                tab.diagnostics.navigationError = null
                tab.diagnostics.documentResponse = null
                tab.currentUrl = url
                tab.isLoading = true
            }

            override fun onReceivedError(
                view: WebView,
                request: WebResourceRequest?,
                error: WebResourceError?,
            ) {
                if (request?.isForMainFrame != true) return
                if (tab.certificateWarning != null) return
                val description = error?.description?.toString() ?: "Navigation failed"
                val host = request.url.host
                val cannotReachHost =
                    error?.errorCode == WebViewClient.ERROR_CONNECT ||
                        error?.errorCode == WebViewClient.ERROR_HOST_LOOKUP
                tab.diagnostics.navigationError =
                    if (cannotReachHost && host != null && isLoopbackHost(host)) {
                        "$description. Loopback addresses refer to the device running Kelpie. " +
                            "Check that the server is listening there, or use the server's LAN address if it runs on another machine."
                    } else {
                        description
                    }
            }

            override fun onReceivedHttpError(
                view: WebView,
                request: WebResourceRequest?,
                errorResponse: WebResourceResponse?,
            ) {
                if (request?.isForMainFrame != true) return
                val code = errorResponse?.statusCode ?: return
                tab.diagnostics.documentResponse = DocumentResponse(request.url.toString(), code, errorResponse.mimeType)
                if (code >= 400) {
                    tab.diagnostics.navigationError = "HTTP $code"
                }
            }

            override fun shouldOverrideUrlLoading(
                view: WebView,
                request: WebResourceRequest,
            ): Boolean {
                val blocked = externalApps?.intercept(view, request) ?: ExternalAppLinks.isAppLink(request.url)
                if (!blocked && request.isForMainFrame) {
                    tab.pendingNavigationUrl = request.url.toString()
                }
                return blocked
            }

            override fun onReceivedSslError(
                view: WebView,
                handler: SslErrorHandler,
                error: SslError,
            ) {
                val evaluation = CertificateTrustEvaluator.evaluate(error, partition)
                if (evaluation.allowed) {
                    handler.proceed()
                    return
                }
                val warning = evaluation.warning
                if (warning.matchesNavigation(tab.pendingNavigationUrl, view.url ?: tab.currentUrl)) {
                    tab.certificateWarning = warning
                    tab.diagnostics.navigationError = null
                    tab.isLoading = false
                }
                handler.cancel()
            }

            override fun onPageCommitVisible(
                view: WebView,
                url: String,
            ) {
                tab.currentUrl = url
                val uri = Uri.parse(url)
                val host = uri.host
                origin.text =
                    if (host != null && (uri.scheme == "https" || uri.scheme == "http")) {
                        val port = if (uri.port == -1) "" else ":${uri.port}"
                        "${uri.scheme}://$host$port"
                    } else {
                        "Pop-up"
                    }
                handlerContext.browserDocumentChanged?.invoke(tab.id)
            }

            override fun onPageFinished(
                view: WebView,
                url: String,
            ) {
                tab.currentUrl = url
                tab.isLoading = false
                view.evaluateJavascript(JsBridge.NETWORK_BRIDGE_SCRIPT, null)
                view.evaluateJavascript(ConsoleHandler.BRIDGE_SCRIPT, null)
                if (!WebSocketHandler.isDocumentStartSupported) {
                    view.evaluateJavascript(WebSocketHandler.BRIDGE_SCRIPT, null)
                }
            }
        }

    private fun shouldQueueDialogsForAgent(
        tab: BrowserTab,
        opener: WebView,
        openerTabId: String?,
    ): Boolean {
        val store = handlerContext.tabStore
        val tabLeased = store?.memoryManager?.hasActiveAgentLease(tab) == true
        val openerTab = store?.findControllableTabByWebView(opener) ?: openerTabId?.let { store?.findControllableTab(it) }
        val openerLeased = openerTab != null && store?.memoryManager?.hasActiveAgentLease(openerTab) == true
        return shouldQueueDialogForAgent(
            tabHasAgentLease = tabLeased,
            openerHasAgentLease = openerLeased,
            autoHandler = handlerContext.dialogState.autoHandler,
        )
    }

    private fun popupWebChromeClient(
        tab: BrowserTab,
        opener: WebView,
        openerTabId: String?,
        partition: String?,
        dismissPopup: () -> Unit,
    ): WebChromeClient =
        object : WebChromeClient() {
            override fun onReceivedTitle(
                view: WebView,
                title: String?,
            ) {
                tab.pageTitle = title ?: ""
            }

            override fun onJsAlert(
                view: WebView,
                url: String?,
                message: String?,
                result: JsResult,
            ): Boolean {
                if (!shouldQueueDialogsForAgent(tab, opener, openerTabId)) return false
                handlerContext.dialogState.enqueue(
                    DialogState.PendingDialog(
                        tabId = tab.id,
                        type = "alert",
                        message = message.orEmpty(),
                        defaultText = null,
                        jsResult = result,
                        jsPromptResult = null,
                    ),
                )
                return true
            }

            override fun onJsConfirm(
                view: WebView,
                url: String?,
                message: String?,
                result: JsResult,
            ): Boolean {
                if (!shouldQueueDialogsForAgent(tab, opener, openerTabId)) return false
                handlerContext.dialogState.enqueue(
                    DialogState.PendingDialog(
                        tabId = tab.id,
                        type = "confirm",
                        message = message.orEmpty(),
                        defaultText = null,
                        jsResult = result,
                        jsPromptResult = null,
                    ),
                )
                return true
            }

            override fun onJsPrompt(
                view: WebView,
                url: String?,
                message: String?,
                defaultValue: String?,
                result: JsPromptResult,
            ): Boolean {
                if (!shouldQueueDialogsForAgent(tab, opener, openerTabId)) return false
                handlerContext.dialogState.enqueue(
                    DialogState.PendingDialog(
                        tabId = tab.id,
                        type = "prompt",
                        message = message.orEmpty(),
                        defaultText = defaultValue,
                        jsResult = null,
                        jsPromptResult = result,
                    ),
                )
                return true
            }

            override fun onCreateWindow(
                view: WebView,
                isDialog: Boolean,
                isUserGesture: Boolean,
                resultMsg: Message,
            ): Boolean = if (isDialog) open(view, tab.id, partition, resultMsg) else openTab(partition, resultMsg)

            override fun onCloseWindow(window: WebView) {
                // Post dismissal and WebView.destroy() off WebView's own callback stack.
                mainHandler.post { dismissPopup() }
            }
        }

    companion object {
        fun popupWindowId(tabId: String): String = "popup-$tabId"

        internal fun shouldQueueDialogForAgent(
            tabHasAgentLease: Boolean,
            openerHasAgentLease: Boolean,
            autoHandler: String?,
        ): Boolean = tabHasAgentLease || openerHasAgentLease || autoHandler != null
    }
}
