package com.kelpie.browser.handlers

import android.content.Intent
import android.net.Uri
import android.webkit.WebView
import com.kelpie.browser.KelpieEnvironment
import com.kelpie.browser.ai.openai.OpenAIJson
import com.kelpie.browser.browser.TabCompatibility
import com.kelpie.browser.nativecore.BrowserGatewayNative
import com.kelpie.browser.network.Router
import com.kelpie.browser.network.errorResponse
import com.kelpie.browser.network.successResponse
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.WeakHashMap

internal class CompatibilityHandler(
    private val ctx: HandlerContext,
    private val capture: suspend (Boolean) -> Map<String, Any?> = ::captureIdentity,
) {
    private val singleViews = WeakHashMap<WebView, TabCompatibility>()

    fun register(router: Router) {
        router.register("get-compatibility-mode") { request(it, status = true) }
        router.register("set-compatibility-mode") { request(it) }
        router.register("refresh-compatibility-mode") { request(it, refresh = true) }
    }

    private suspend fun request(
        body: Map<String, Any?>,
        status: Boolean = false,
        refresh: Boolean = false,
    ): Map<String, Any?> {
        if (refresh && "tabId" !in body) return capture(true) - "overrides"
        val id =
            (body["tabId"] as? String)?.takeIf { it.isNotEmpty() }
                ?: return errorResponse("INVALID_PARAMS", "tabId is required")
        val enabled =
            status ||
                refresh ||
                (body["enabled"] as? Boolean ?: return errorResponse("INVALID_PARAMS", "enabled must be a boolean"))
        val store = ctx.tabStore
        val tab = store?.findControllableTab(id)
        val view =
            tab?.webView ?: ctx.webView?.takeIf { store == null && id == "0" }
                ?: return errorResponse("TAB_NOT_FOUND", "Unknown compatibility tab")
        val mode = tab?.compatibility ?: singleViews.getOrPut(view) { TabCompatibility() }
        if (status) return successResponse(mode.status(id))
        val result = if (enabled) capture(refresh) else null
        if (result != null && result["success"] != true) return result

        // The OS may have kept Kelpie in the background during capture.
        if (ctx.tabStore !== store || (if (store != null) store.findControllableTab(id)?.liveWebView else ctx.webView) !== view) {
            return errorResponse("TAB_CHANGED", "The compatibility tab closed or changed")
        }
        try {
            mode.update(view.settings, result)
        } catch (_: RuntimeException) {
            return errorResponse("WEBVIEW_ERROR", "The WebView could not apply the browser identity")
        }
        val fields = mode.status(id)
        return successResponse(if (result != null) fields + ("cached" to result["cached"]) else fields)
    }
}

private suspend fun captureIdentity(refresh: Boolean): Map<String, Any?> =
    withContext(Dispatchers.IO) {
        val context = KelpieEnvironment.app
        val path = context.noBackupFilesDir.resolve("compatibility.json").absolutePath
        val result =
            BrowserGatewayNative.captureCompatibility(path, refresh) { url ->
                val intent =
                    Intent(Intent.ACTION_VIEW, Uri.parse(url))
                        .addCategory(Intent.CATEGORY_BROWSABLE)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                runCatching {
                    if (intent.resolveActivity(context.packageManager)?.packageName == context.packageName) {
                        false
                    } else {
                        context.startActivity(intent)
                        true
                    }
                }.getOrDefault(false)
            }
        result?.let(OpenAIJson::parseObjectOrNull)?.let(OpenAIJson::toMap)
            ?: errorResponse("WEBVIEW_ERROR", "Could not capture the browser identity")
    }
