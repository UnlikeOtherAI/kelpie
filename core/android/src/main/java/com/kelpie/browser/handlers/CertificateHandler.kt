package com.kelpie.browser.handlers

import android.os.Handler
import android.os.Looper
import com.kelpie.browser.browser.BrowserTab
import com.kelpie.browser.network.Router
import com.kelpie.browser.network.errorResponse
import com.kelpie.browser.network.successResponse
import kotlinx.coroutines.delay

private val certMainHandler = Handler(Looper.getMainLooper())

class CertificateHandler(
    private val ctx: HandlerContext,
) {
    fun register(router: Router) {
        router.register("get-certificate-warning") { getWarning(it) }
        router.register("handle-certificate-warning") { handleWarning(it) }
    }

    private fun resolveTab(body: Map<String, Any?>): Pair<BrowserTab?, Map<String, Any?>?> {
        val tabId = body["tabId"] as? String
        val store =
            ctx.tabStore
                ?: return Pair(null, errorResponse("NO_WEBVIEW", "No browser tab store available"))
        if (tabId != null) {
            val found =
                store.tabs.value.firstOrNull { it.id == tabId }
                    ?: return Pair(null, errorResponse("TAB_NOT_FOUND", "No tab matched id $tabId"))
            return Pair(found, null)
        }
        val active =
            store.activeTab
                ?: return Pair(null, errorResponse("NO_WEBVIEW", "No active browser tab"))
        return Pair(active, null)
    }

    private fun getWarning(body: Map<String, Any?>): Map<String, Any?> {
        val (tab, err) = resolveTab(body)
        if (err != null) return err
        val warning =
            tab?.certificateWarning
                ?: return successResponse(mapOf("showing" to false, "warning" to null))
        return successResponse(mapOf("showing" to true, "warning" to warning.toApiMap()))
    }

    private suspend fun handleWarning(body: Map<String, Any?>): Map<String, Any?> {
        val action =
            when ((body["action"] as? String)?.lowercase()) {
                "proceed", "accept" -> "proceed"
                "cancel", "dismiss" -> "cancel"
                else -> return errorResponse("INVALID_PARAMS", "action must be proceed or cancel")
            }
        val (tab, err) = resolveTab(body)
        if (err != null) return err
        val target = tab ?: return errorResponse("NO_WEBVIEW", "No active browser tab")
        if (target.certificateWarning == null) {
            return errorResponse(
                "NO_CERTIFICATE_WARNING",
                "No TLS/SSL certificate warning is currently showing",
            )
        }

        if (action == "cancel") {
            certMainHandler.post { target.cancelCertificateWarning() }
            return successResponse(
                mapOf(
                    "action" to "cancel",
                    "url" to target.currentUrl,
                ),
            )
        }

        val start = System.currentTimeMillis()
        target.diagnostics.navigationError = null
        target.isLoading = true
        certMainHandler.post { target.proceedPastCertificateWarning() }
        delay(100)
        val timeout = (body["timeout"] as? Int) ?: 10000
        while (System.currentTimeMillis() - start < timeout) {
            target.certificateWarning?.let { return it.warningErrorResponse() }
            target.diagnostics.navigationError?.let { return errorResponse("NAVIGATION_ERROR", it) }
            if (!target.isLoading && target.currentUrl.isNotEmpty()) {
                return successResponse(
                    mapOf(
                        "action" to "proceed",
                        "url" to target.currentUrl,
                        "title" to target.pageTitle,
                        "loadTime" to (System.currentTimeMillis() - start),
                    ),
                )
            }
            delay(100)
        }
        target.certificateWarning?.let { return it.warningErrorResponse() }
        target.diagnostics.navigationError?.let { return errorResponse("NAVIGATION_ERROR", it) }
        return errorResponse("TIMEOUT", "Navigation did not complete within ${timeout}ms")
    }
}
