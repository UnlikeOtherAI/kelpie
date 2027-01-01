package com.kelpie.browser.ui

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.kelpie.browser.browser.BrowserTab
import com.kelpie.browser.browser.TabStore
import com.kelpie.browser.device.DeviceInfo
import com.kelpie.browser.handlers.HandlerContext
import com.kelpie.browser.network.PairApprovalCoordinator
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.filterNotNull

/** Time one panel needs to leave before the next one is presented. */
private const val PANEL_SWAP_DELAY_MS = 400L

/** Which secondary panels are open. The menu, the toolbar and the HTTP API all change it here. */
@Stable
internal class BrowserPanelState {
    var settings by mutableStateOf(false)
    var pairedClients by mutableStateOf(false)
    var bookmarks by mutableStateOf(false)
    var downloads by mutableStateOf(false)
    var history by mutableStateOf(false)
    var networkInspector by mutableStateOf(false)
    var ai by mutableStateOf(false)
    var tabOverview by mutableStateOf(false)

    fun closeAll() {
        settings = false
        pairedClients = false
        bookmarks = false
        downloads = false
        history = false
        networkInspector = false
        ai = false
        tabOverview = false
    }

    /** Opens the panel a `show-panel` request names. */
    fun open(panel: String) {
        when (panel) {
            "history" -> history = true
            "bookmarks" -> bookmarks = true
            "network-inspector" -> networkInspector = true
            "settings" -> settings = true
            "ai" -> ai = true
        }
    }
}

/** Server and discovery state, read on demand because both start after the first frame. */
internal class LocalControlStatus(
    val isServerRunning: () -> Boolean,
    val isMDNSAdvertising: () -> Boolean,
)

/** Every panel the browser presents over the page. */
@Composable
internal fun BrowserPanels(
    panels: BrowserPanelState,
    tabStore: TabStore,
    tabs: List<BrowserTab>,
    activeTabId: String?,
    deviceInfo: DeviceInfo,
    status: LocalControlStatus,
    pairingCoordinator: PairApprovalCoordinator,
    pageTitle: String,
    currentUrl: String,
    onNavigate: (String) -> Unit,
    onShowWelcome: () -> Unit,
) {
    if (panels.tabOverview) {
        KelpieSheet(onDismiss = { panels.tabOverview = false }, fullHeight = true) {
            BrowserTabOverview(tabs, activeTabId, {
                tabStore.selectTab(it)
                panels.tabOverview = false
            }, tabStore::closeTab, {
                tabStore.addTab()
                panels.tabOverview = false
            }, { panels.tabOverview = false })
        }
    }
    if (panels.settings) {
        KelpieSheet(onDismiss = { panels.settings = false }, fullHeight = true) {
            SettingsScreen(
                deviceInfo = deviceInfo,
                tabSettings = {
                    val tab = tabs.firstOrNull { it.id == activeTabId }
                    val gateway = tabStore.handlerContext.browserGateway
                    if (tab != null && gateway != null) CompatibilitySettings(tab, gateway)
                },
                isServerRunning = status.isServerRunning,
                isMDNSAdvertising = status.isMDNSAdvertising,
                onShowWelcome = {
                    panels.settings = false
                    onShowWelcome()
                },
                onDone = { panels.settings = false },
                onNavigate = { url ->
                    panels.settings = false
                    onNavigate(url)
                },
                onShowPairedClients = {
                    panels.settings = false
                    panels.pairedClients = true
                },
            )
        }
    }
    if (panels.pairedClients) {
        KelpieSheet(onDismiss = { panels.pairedClients = false }, fullHeight = true) {
            PairedClientsScreen(coordinator = pairingCoordinator, onBack = { panels.pairedClients = false })
        }
    }
    PairingDialog(coordinator = pairingCoordinator)
    if (panels.bookmarks) {
        BookmarksSheet(currentTitle = pageTitle, currentUrl = currentUrl, onNavigate = onNavigate, onDismiss = { panels.bookmarks = false })
    }
    if (panels.downloads) DownloadsDialog { panels.downloads = false }
    if (panels.history) {
        KelpieSheet(onDismiss = { panels.history = false }, fullHeight = true) {
            HistorySheet(onNavigate = onNavigate, onDismiss = { panels.history = false })
        }
    }
    if (panels.networkInspector) {
        KelpieSheet(onDismiss = { panels.networkInspector = false }, fullHeight = true) {
            NetworkInspectorSheet(onDismiss = { panels.networkInspector = false })
        }
    }
    if (panels.ai) {
        KelpieSheet(onDismiss = { panels.ai = false }) {
            AIStatusSheet(onDismiss = { panels.ai = false })
        }
    }
}

/**
 * Presents the panel a `show-panel` request names. The request is taken from the flow
 * rather than used as an effect key: clearing it would otherwise cancel this work at
 * its first suspension, before the panel opens.
 */
@Composable
internal fun PanelRequests(
    handlerContext: HandlerContext,
    panels: BrowserPanelState,
) {
    LaunchedEffect(handlerContext, panels) {
        handlerContext.activePanel.filterNotNull().collect { panel ->
            handlerContext.clearPanel()
            panels.closeAll()
            delay(PANEL_SWAP_DELAY_MS)
            panels.open(panel)
        }
    }
}
