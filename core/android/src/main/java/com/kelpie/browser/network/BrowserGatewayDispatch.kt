package com.kelpie.browser.network

/** Resolve the renderer once, before any suspension. An explicit target must still exist on return. */
class BrowserGatewayDispatch<T : Any>(
    private val active: () -> String,
    private val renderer: (String) -> T?,
) {
    suspend fun execute(
        method: String,
        params: Map<String, Any?>,
        pinned: String?,
        operation: suspend (T?) -> Map<String, Any?>,
    ): Map<String, Any?> {
        val requested = params["tabId"] as? String
        if ("tabId" in params && requested == null) return errorResponse("INVALID_PARAMS", "tabId must be a string")
        if (pinned != null && (pinned != active() || (requested != null && requested != pinned))) {
            return errorResponse("TAB_CHANGED", "The pinned tab changed")
        }
        if (method in setOf("get-tabs", "switch-tab", "close-tab", "new-tab", "delete-partition")) return operation(null)
        if (method == "refresh-compatibility-mode" && requested == null) return operation(null)
        val id = requested ?: pinned ?: active()
        val view = renderer(id)
        if (view == null && (requested != null || pinned != null)) return errorResponse("TAB_NOT_FOUND", "Unknown target tab")
        val result = operation(view)
        return if (renderer(id) !== view || (pinned != null && active() != pinned)) {
            errorResponse("TAB_CHANGED", "The target renderer changed during dispatch")
        } else {
            result
        }
    }
}
