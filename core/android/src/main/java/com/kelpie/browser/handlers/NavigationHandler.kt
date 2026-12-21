package com.kelpie.browser.handlers

import android.net.Uri
import android.os.Handler
import android.os.Looper
import com.kelpie.browser.network.Router
import com.kelpie.browser.network.errorResponse
import com.kelpie.browser.network.successResponse
import kotlinx.coroutines.delay
import java.util.UUID

private val mainHandler = Handler(Looper.getMainLooper())

class NavigationHandler(
    private val ctx: HandlerContext,
) {
    fun register(router: Router) {
        router.register("navigate") { navigate(it) }
        router.register("back") { back() }
        router.register("forward") { forward() }
        router.register("reload") { reload() }
        router.register("get-current-url") { getCurrentUrl() }
        router.register("set-home") { setHome(it) }
        router.register("get-home") { getHome() }
    }

    private suspend fun navigate(body: Map<String, Any?>): Map<String, Any?> {
        val url = body["url"] as? String ?: return errorResponse("MISSING_PARAM", "url is required")
        val scheme = runCatching { Uri.parse(url).scheme?.lowercase() }.getOrNull()
        if (scheme != "http" && scheme != "https") {
            return errorResponse("INVALID_URL", "Missing or invalid URL")
        }
        val wv = ctx.webView ?: return errorResponse("NO_WEBVIEW", "No WebView")
        val diagnostics = ctx.diagnosticsFor(wv)
        val owningTab =
            ctx.tabStore
                ?.tabs
                ?.value
                ?.firstOrNull { it.liveWebView === wv }
        // A same-URL reload must replace the document before a subsequent snapshot can be trusted.
        val marker = "__kelpie_navigation_${UUID.randomUUID().toString().replace("-", "")}"
        val previousUrl = ctx.evaluateJSReturningJSON("(window['$marker'] = true, {url: location.href})")["url"] as? String
        val stateScript = "({url: location.href, title: document.title, readyState: document.readyState, sameDocument: window['$marker'] === true})"
        mainHandler.post {
            if (mayNavigate()) {
                owningTab?.certificateWarning = null
                owningTab?.pendingNavigationUrl = url
                diagnostics?.navigationError = null
                wv.loadUrl(url)
            }
        }
        // Wait for page to start loading then finish
        delay(100)
        val timeout = (body["timeout"] as? Int) ?: 10000
        val start = System.currentTimeMillis()
        while (System.currentTimeMillis() - start < timeout) {
            owningTab?.certificateWarning?.let { warning ->
                return warning.warningErrorResponse()
            }
            diagnostics?.navigationError?.let { err ->
                return errorResponse("NAVIGATION_ERROR", err)
            }
            val result = navigationState(stateScript)
            owningTab?.certificateWarning?.let { warning ->
                return warning.warningErrorResponse()
            }
            diagnostics?.navigationError?.let { return errorResponse("NAVIGATION_ERROR", it) }
            if (hasLoaded(result, url, previousUrl)) {
                return successResponse(
                    mapOf(
                        "url" to (result["url"] ?: url),
                        "title" to (result["title"] ?: ""),
                        "loadTime" to (System.currentTimeMillis() - start),
                    ),
                )
            }
            delay(100)
        }
        // Timeout reached. If the requested page is actually fully loaded, allow
        // success; otherwise return the last captured navigation error.
        val finalState = navigationState(stateScript)
        owningTab?.certificateWarning?.let { return it.warningErrorResponse() }
        diagnostics?.navigationError?.let { return errorResponse("NAVIGATION_ERROR", it) }
        val finalUrl = finalState["url"] as? String
        if (hasLoaded(finalState, url, previousUrl)) {
            return successResponse(
                mapOf(
                    "url" to finalUrl,
                    "title" to (finalState["title"] ?: ""),
                    "loadTime" to timeout,
                ),
            )
        }
        return errorResponse("TIMEOUT", "Navigation did not complete within ${timeout}ms")
    }

    private suspend fun back(): Map<String, Any?> {
        val wv = ctx.webView ?: return errorResponse("NO_WEBVIEW", "No WebView")
        mainHandler.post { if (mayNavigate()) wv.goBack() }
        delay(200)
        val result = ctx.navigationSnapshot()
        return successResponse(result)
    }

    private suspend fun forward(): Map<String, Any?> {
        val wv = ctx.webView ?: return errorResponse("NO_WEBVIEW", "No WebView")
        mainHandler.post { if (mayNavigate()) wv.goForward() }
        delay(200)
        val result = ctx.navigationSnapshot()
        return successResponse(result)
    }

    private suspend fun reload(): Map<String, Any?> {
        val wv = ctx.webView ?: return errorResponse("NO_WEBVIEW", "No WebView")
        mainHandler.post { if (mayNavigate()) wv.reload() }
        delay(100)
        val timeout = 10000
        val start = System.currentTimeMillis()
        while (System.currentTimeMillis() - start < timeout) {
            val result = ctx.navigationSnapshot()
            if (result["readyState"] == "complete") {
                return successResponse(
                    mapOf(
                        "url" to (result["url"] ?: wv.url ?: ""),
                        "title" to (result["title"] ?: wv.title ?: ""),
                        "loadTime" to (System.currentTimeMillis() - start),
                    ),
                )
            }
            delay(100)
        }
        val finalState = ctx.navigationSnapshot()
        return successResponse(
            mapOf(
                "url" to (finalState["url"] ?: wv.url ?: ""),
                "title" to (finalState["title"] ?: wv.title ?: ""),
                "loadTime" to timeout,
            ),
        )
    }

    private fun mayNavigate(): Boolean = ctx.remoteDocumentGuard?.invoke() != false && ctx.remoteNavigationStart?.invoke() != false

    private suspend fun navigationState(script: String): Map<String, Any?> = if (ctx.remoteNavigationReadGuard != null) ctx.navigationSnapshot() else ctx.evaluateJSReturningJSON(script)

    private fun hasLoaded(
        state: Map<String, Any?>,
        requested: String,
        previous: String?,
    ): Boolean = if (ctx.remoteNavigationReadGuard != null) state["readyState"] == "complete" else NavigationCompletion.hasLoaded(state, requested, previous)

    private suspend fun getCurrentUrl(): Map<String, Any?> {
        val result = ctx.evaluateJSReturningJSON("({url: location.href, title: document.title})")
        return successResponse(result)
    }

    private fun setHome(body: Map<String, Any?>): Map<String, Any?> {
        val url = body["url"] as? String
        if (url.isNullOrEmpty()) return errorResponse("MISSING_PARAM", "url is required")
        com.kelpie.browser.browser.HomeStore
            .setUrl(url)
        return successResponse(mapOf("url" to url))
    }

    private fun getHome(): Map<String, Any?> = successResponse(mapOf("url" to com.kelpie.browser.browser.HomeStore.url))
}
