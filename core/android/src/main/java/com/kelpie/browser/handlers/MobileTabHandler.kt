package com.kelpie.browser.handlers

import com.kelpie.browser.browser.BrowserTab
import com.kelpie.browser.browser.PartitionRegistry
import com.kelpie.browser.browser.PopupTabEntry
import com.kelpie.browser.network.Router
import com.kelpie.browser.network.errorResponse
import com.kelpie.browser.network.successResponse

class MobileTabHandler(
    private val ctx: HandlerContext,
    private val selectNewTab: Boolean = false,
) {
    fun register(router: Router) {
        router.register("get-tabs") { getTabs() }
        router.register("new-tab") { newTab(it) }
        router.register("switch-tab") { switchTab(it) }
        router.register("close-tab") { closeTab(it) }
        router.register("get-partitions") {
            successResponse(
                mapOf(
                    "partitions" to
                        PartitionRegistry.listing(
                            ctx.tabStore?.allControllableTabs().orEmpty(),
                        ),
                ),
            )
        }
        router.register("delete-partition") { body ->
            val id = body["id"] as? String
            val tabs = ctx.tabStore
            when {
                id == null -> errorResponse("MISSING_PARAM", "id required")
                tabs == null -> errorResponse("NO_TAB_STORE", "Tab store not available")
                else -> PartitionRegistry.delete(id, tabs)
            }
        }
    }

    private suspend fun getTabs(): Map<String, Any?> {
        val tabStore = ctx.tabStore
        if (tabStore == null) {
            val wv = ctx.webView
            val tab =
                mapOf(
                    "id" to "0",
                    "windowId" to "main",
                    "url" to (wv?.url ?: ""),
                    "title" to (wv?.title ?: ""),
                    "active" to true,
                    "isLoading" to false,
                )
            return successResponse(
                mapOf("windowId" to "main", "tabs" to listOf(tab), "count" to 1, "activeTab" to "0"),
            )
        }

        val tabs =
            tabStore.tabs.value.map { tab ->
                tabInfo(tab = tab, activeTabId = tabStore.activeTabId.value)
            } +
                tabStore.popupEntries().map { entry ->
                    popupTabInfo(entry)
                }
        return successResponse(
            mapOf(
                "windowId" to "main",
                "tabs" to tabs,
                "count" to tabs.size,
                "activeTab" to (tabStore.activeTabId.value ?: ""),
            ),
        )
    }

    private fun newTab(body: Map<String, Any?>): Map<String, Any?> {
        if (body.containsKey("engine") && body["engine"] != null) {
            val engine = body["engine"] as? String
            if (engine != "webkit" && engine != "chromium") {
                return errorResponse("INVALID_PARAM", "engine must be webkit or chromium")
            }
            if (engine != "chromium") {
                return errorResponse("ENGINE_UNAVAILABLE", "This platform only supports the chromium engine")
            }
        }
        val tabStore = ctx.tabStore ?: return errorResponse("NO_TAB_STORE", "Tab store not available")
        val url = body["url"] as? String
        val tab =
            try {
                val options = PartitionRegistry.validate(body)
                tabStore.addTab(url, options.partition, options.name, select = selectNewTab)
            } catch (failure: PartitionRegistry.Failure) {
                return failure.response()
            }
        return successResponse(
            mapOf(
                "tabId" to tab.id,
                "tab" to tabInfo(tab = tab, activeTabId = tabStore.activeTabId.value),
                "tabCount" to tabStore.tabs.value.size,
                "windowId" to "main",
            ),
        )
    }

    private fun switchTab(body: Map<String, Any?>): Map<String, Any?> {
        val tabStore = ctx.tabStore ?: return errorResponse("NO_TAB_STORE", "Tab store not available")
        val tabId =
            parseTabId(body)
                ?: return errorResponse("MISSING_PARAM", "tabId (UUID string) is required")
        val tab = tabStore.tabs.value.firstOrNull { it.id == tabId }
        if (tab != null) {
            tabStore.selectTab(tabId)
            return successResponse(
                mapOf(
                    "tab" to tabInfo(tab = tab, activeTabId = tabStore.activeTabId.value),
                    "windowId" to "main",
                ),
            )
        }
        val popup =
            tabStore.popupEntries().firstOrNull { it.tab.id == tabId }
                ?: return errorResponse("TAB_NOT_FOUND", "No tab with id $tabId")
        if (!tabStore.focusPopup(tabId)) {
            return errorResponse("TAB_NOT_FOUND", "No tab with id $tabId")
        }
        return successResponse(
            mapOf(
                "tab" to popupTabInfo(popup),
                "windowId" to popup.windowId,
            ),
        )
    }

    private fun closeTab(body: Map<String, Any?>): Map<String, Any?> {
        val tabStore = ctx.tabStore ?: return errorResponse("NO_TAB_STORE", "Tab store not available")
        val tabId =
            parseTabId(body)
                ?: return errorResponse("MISSING_PARAM", "tabId (UUID string) is required")
        val popup = tabStore.popupEntries().firstOrNull { it.tab.id == tabId }
        if (popup != null) {
            if (!tabStore.closePopup(tabId)) {
                return errorResponse("TAB_NOT_FOUND", "No tab with id $tabId")
            }
            return successResponse(
                mapOf(
                    "closed" to tabId,
                    "tabCount" to tabStore.tabs.value.size,
                    "windowId" to popup.windowId,
                ),
            )
        }
        val exists = tabStore.tabs.value.any { it.id == tabId }
        if (!exists) {
            return errorResponse("TAB_NOT_FOUND", "No tab with id $tabId")
        }
        tabStore.closeTab(tabId)
        return successResponse(
            mapOf(
                "closed" to tabId,
                "tabCount" to tabStore.tabs.value.size,
                "windowId" to "main",
            ),
        )
    }

    private fun parseTabId(body: Map<String, Any?>): String? = body["tabId"] as? String ?: body["id"] as? String

    private fun tabInfo(
        tab: BrowserTab,
        activeTabId: String?,
    ): Map<String, Any?> =
        formatTabInfo(
            id = tab.id,
            windowId = "main",
            url = tab.currentUrl,
            title = tab.pageTitle,
            active = tab.id == activeTabId,
            isLoading = tab.isLoading,
            name = tab.name,
            partition = tab.partition,
        )

    private fun popupTabInfo(entry: PopupTabEntry): Map<String, Any?> =
        formatTabInfo(
            id = entry.tab.id,
            windowId = entry.windowId,
            url = entry.tab.currentUrl,
            title = entry.tab.pageTitle,
            active = false,
            isLoading = entry.tab.isLoading,
            name = entry.tab.name,
            partition = entry.tab.partition,
            isPopup = true,
            openerTabId = entry.openerTabId,
        )

    companion object {
        internal fun formatTabInfo(
            id: String,
            windowId: String,
            url: String,
            title: String,
            active: Boolean,
            isLoading: Boolean,
            name: String? = null,
            partition: String? = null,
            isPopup: Boolean = false,
            openerTabId: String? = null,
        ): Map<String, Any?> =
            buildMap {
                put("id", id)
                put("windowId", windowId)
                put("url", url)
                put("title", title)
                put("active", active)
                put("isLoading", isLoading)
                if (isPopup) {
                    put("isPopup", true)
                    openerTabId?.let { put("openerTabId", it) }
                }
                name?.let { put("name", it) }
                partition?.let {
                    put("partition", it)
                    put("persistent", true)
                }
            }
    }
}
