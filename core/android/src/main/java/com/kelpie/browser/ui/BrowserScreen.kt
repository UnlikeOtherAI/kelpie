package com.kelpie.browser.ui

import android.app.Activity
import android.content.Context
import android.webkit.WebView
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.windowInsetsBottomHeight
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.compositeOver
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.kelpie.browser.FeatureFlags
import com.kelpie.browser.browser.BrowserState
import com.kelpie.browser.browser.KeyboardObserver
import com.kelpie.browser.browser.SessionStore
import com.kelpie.browser.browser.TabStore
import com.kelpie.browser.connect.NessieConnection
import com.kelpie.browser.device.DeviceInfo
import com.kelpie.browser.handlers.HandlerContext
import com.kelpie.browser.handlers.ScriptPlaybackState
import com.kelpie.browser.handlers.Snapshot3DBridge
import com.kelpie.browser.handlers.enter3DInspector
import com.kelpie.browser.network.PairApprovalCoordinator
import com.kelpie.browser.network.Router
import kotlinx.coroutines.launch

@Composable
fun BrowserScreen(
    deviceInfo: DeviceInfo,
    router: Router,
    handlerContext: HandlerContext,
    scriptPlaybackState: ScriptPlaybackState,
    activity: Activity,
    isServerRunning: () -> Boolean,
    isMDNSAdvertising: () -> Boolean,
    pairingCoordinator: PairApprovalCoordinator,
) {
    val panels = remember { BrowserPanelState() }
    val browserState = remember { BrowserState() }
    val context = LocalContext.current
    val tabStore = remember { TabStore(context, handlerContext, browserState) }
    val tabs by tabStore.tabs.collectAsState()
    val activeTabId by tabStore.activeTabId.collectAsState()
    val currentUrl by browserState.currentUrl.collectAsState()
    val isLoading by browserState.isLoading.collectAsState()
    val canGoBack by browserState.canGoBack.collectAsState()
    val canGoForward by browserState.canGoForward.collectAsState()
    val progress by browserState.progress.collectAsState()
    val pageTitle by browserState.pageTitle.collectAsState()
    val composeView = LocalView.current
    val isTablet = remember(context) { context.isTabletDevice() }
    val coroutineScope = rememberCoroutineScope()
    var showWelcome by remember { mutableStateOf(shouldShowWelcome(context)) }
    var forceShowWelcome by remember { mutableStateOf(false) }
    var pendingWelcomeFromHelp by remember { mutableStateOf(false) }
    var webView by remember { mutableStateOf<WebView?>(null) }
    val tabletMobileStagePresetId by TabletViewportPresetStore.selectedPresetId.collectAsState()
    var availableTabletViewportPresets by remember { mutableStateOf(TABLET_VIEWPORT_PRESETS) }
    val isIn3DInspector by handlerContext.isIn3DInspectorFlow.collectAsState()
    val isScriptRecording by scriptPlaybackState.isRecording.collectAsState()
    var inspectorMode by remember { mutableStateOf("rotate") }
    val keyboardObserver = remember(composeView.rootView) { KeyboardObserver(composeView.rootView) }
    val sampler =
        remember(activity) {
            com.kelpie.browser.browser
                .ChromeSampler(activity.window)
        }
    val activeTab = tabs.firstOrNull { it.id == activeTabId }
    val pageColor = Color(activeTab?.chromeColor ?: -1)
    val welcomeVisible = !isScriptRecording && showWelcome && (forceShowWelcome || shouldShowWelcome(context))
    // The colour is read from the window, so the welcome card's dimming would tint it.
    // Sampling waits for the card to go and runs again once it has.
    LaunchedEffect(activeTabId, currentUrl, isLoading, welcomeVisible) {
        sampler.cancel()
        if (!isLoading && !welcomeVisible) activeTab?.let(sampler::request)
    }
    DisposableEffect(sampler) { onDispose { sampler.cancel() } }
    var bottomBarCollapsed by remember { mutableStateOf(false) }

    LaunchedEffect(activeTabId) { bottomBarCollapsed = false }

    fun showTabs() {
        tabStore.captureActivePreview()
        panels.tabOverview = true
        bottomBarCollapsed = false
    }

    // Every navigation a person starts, from the address field or from a panel.
    fun navigate(url: String) {
        NessieConnection.personInteracted()
        val tab = tabStore.activeTab
        if (tab != null) {
            tab.certificateWarning = null
            tab.pendingNavigationUrl = url
            tab.isStartPage = false
            tab.currentUrl = url
            val targetWebView = tab.webView
            webView = targetWebView
            targetWebView.loadUrl(url)
            return
        }
        webView?.loadUrl(url)
    }

    DisposableEffect(keyboardObserver) {
        handlerContext.keyboardObserver = keyboardObserver
        onDispose {
            if (handlerContext.keyboardObserver === keyboardObserver) {
                handlerContext.keyboardObserver = null
            }
            keyboardObserver.dispose()
        }
    }

    DisposableEffect(tabStore) {
        handlerContext.tabStore = tabStore
        onDispose {
            if (handlerContext.tabStore === tabStore) {
                handlerContext.tabStore = null
            }
        }
    }

    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner) {
        val observer =
            LifecycleEventObserver { _, event ->
                if (event == Lifecycle.Event.ON_STOP) {
                    SessionStore.save(context, tabStore.tabs.value, tabStore.activeTabId.value)
                }
            }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose { lifecycleOwner.lifecycle.removeObserver(observer) }
    }

    suspend fun toggle3DInspector() {
        if (handlerContext.isIn3DInspector) {
            runCatching { handlerContext.evaluateJS(Snapshot3DBridge.EXIT_SCRIPT) }
            handlerContext.mark3DInspectorInactive()
            inspectorMode = "rotate"
            return
        }

        runCatching { handlerContext.enter3DInspector() }
        val active = runCatching { handlerContext.evaluateJS("!!window.__m3d") }.getOrNull()
        if (active?.contains("true") == true) {
            handlerContext.isIn3DInspector = true
            inspectorMode = "rotate"
            runCatching { handlerContext.evaluateJS(Snapshot3DBridge.setModeScript(inspectorMode)) }
        }
    }

    suspend fun set3DInspectorMode(mode: String) {
        if (!handlerContext.isIn3DInspector) return
        val normalized = if (mode == "scroll") "scroll" else "rotate"
        runCatching { handlerContext.evaluateJS(Snapshot3DBridge.setModeScript(normalized)) }
        inspectorMode = normalized
    }

    suspend fun zoom3DInspector(delta: Double) {
        if (!handlerContext.isIn3DInspector) return
        runCatching { handlerContext.evaluateJS(Snapshot3DBridge.zoomByScript(delta)) }
    }

    suspend fun reset3DInspectorView() {
        if (!handlerContext.isIn3DInspector) return
        runCatching { handlerContext.evaluateJS(Snapshot3DBridge.RESET_VIEW_SCRIPT) }
    }

    val toolbarColor = MaterialTheme.colorScheme.surface.copy(alpha = 0.96f)
    SystemBarIcons(activity, statusBarArea = pageColor, navigationBarArea = toolbarColor.compositeOver(pageColor))
    // The page colour continues behind the status bar; the toolbar surface continues
    // behind the navigation bar, so neither system bar sits on a bare window background.
    Box(modifier = Modifier.fillMaxSize().background(pageColor)) {
        if (!isScriptRecording) {
            Box(
                Modifier
                    .align(Alignment.BottomCenter)
                    .fillMaxWidth()
                    .windowInsetsBottomHeight(WindowInsets.navigationBars)
                    .background(toolbarColor),
            )
        }
        Column(
            modifier =
                Modifier
                    .fillMaxSize()
                    .statusBarsPadding()
                    .navigationBarsPadding()
                    .imePadding(),
        ) {
            if (isTablet && !isScriptRecording) {
                TabletTabStrip(tabs, activeTabId, pageColor, { tabStore.addTab() }, tabStore::selectTab, tabStore::closeTab)
                Box(
                    Modifier.fillMaxWidth().height(1.dp).background(
                        Color(
                            com.kelpie.browser.browser.ChromePalette
                                .foreground(activeTab?.chromeColor ?: -1),
                        ).copy(alpha = 0.1f),
                    ),
                )
            }

            com.kelpie.browser.connect
                .ConnectControls(compact = true)
            BrowserViewport(
                tabStore,
                browserState,
                handlerContext,
                tabletMobileStagePresetId,
                onAvailablePresets = { availableTabletViewportPresets = it },
                onScrollDirectionChange = { bottomBarCollapsed = it == ScrollDirection.DOWN },
                onScrolled = { activeTab?.let(sampler::request) },
                onWebViewReady = {
                    webView = it
                    router.webView = it
                    handlerContext.webView = it
                },
                modifier = Modifier.weight(1f).fillMaxWidth(),
            )

            if (!isScriptRecording) {
                BottomBar(
                    activity = activity,
                    currentUrl = currentUrl,
                    canGoBack = canGoBack,
                    canGoForward = canGoForward,
                    isCollapsed = bottomBarCollapsed,
                    onNavigate = ::navigate,
                    onBack = {
                        NessieConnection.personInteracted()
                        webView?.goBack()
                    },
                    onForward = {
                        NessieConnection.personInteracted()
                        webView?.goForward()
                    },
                    isLoading = isLoading,
                    loadOutline = addressLoadOutline(activeTabId, isLoading, progress / 100f),
                    onReload = {
                        NessieConnection.personInteracted()
                        if (isLoading) {
                            tabStore.activeTab?.isLoading = false
                            browserState.updateLoading(false)
                            webView?.stopLoading()
                        } else {
                            webView?.reload()
                        }
                    },
                    onBookmarks = { panels.bookmarks = true },
                    onDownloads = { panels.downloads = true },
                    onShare = { sharePage(context, currentUrl) },
                    onShowTabs = ::showTabs,
                    onExpand = { bottomBarCollapsed = false },
                    show3DInspector = FeatureFlags.is3DInspectorEnabled(context) || isIn3DInspector,
                    is3DInspectorActive = isIn3DInspector,
                    onSnapshot3D = { coroutineScope.launch { toggle3DInspector() } },
                    moreContent = { dismiss, onSnapshot3D ->
                        BrowserMoreMenu(
                            onDismiss = dismiss,
                            onShowTabs = ::showTabs,
                            onAddTab = { tabStore.addTab() },
                            tabCount = tabs.size,
                            onShare = { sharePage(context, currentUrl) },
                            onWelcome = {
                                forceShowWelcome = true
                                showWelcome = true
                            },
                            onSettings = { panels.settings = true },
                            onBookmarks = { panels.bookmarks = true },
                            onHistory = { panels.history = true },
                            onNetworkInspector = { panels.networkInspector = true },
                            onAI = { panels.ai = true },
                            onSnapshot3D = onSnapshot3D,
                            is3DInspectorActive = isIn3DInspector,
                            showMobileViewportToggle = isTablet,
                            mobileViewportPresets = availableTabletViewportPresets,
                            selectedMobileViewportPresetId =
                                availableTabletViewportPresets
                                    .firstOrNull { it.id == tabletMobileStagePresetId }
                                    ?.id,
                            onSelectMobileViewportPreset = { presetId ->
                                val nextPresetId = if (tabletMobileStagePresetId == presetId) null else presetId
                                TabletViewportPresetStore.setSelectedPresetId(nextPresetId)
                            },
                        )
                    },
                )
            }
        }

        if (welcomeVisible) {
            WelcomeCard(
                onDismiss = {
                    showWelcome = false
                    forceShowWelcome = false
                },
            )
        }

        if (isIn3DInspector && !isScriptRecording) {
            Box(
                modifier =
                    Modifier
                        .fillMaxSize()
                        .padding(bottom = 88.dp),
                contentAlignment = Alignment.BottomCenter,
            ) {
                Inspector3DControlsBar(
                    mode = inspectorMode,
                    onSelectMode = { mode ->
                        coroutineScope.launch { set3DInspectorMode(mode) }
                    },
                    onZoomOut = {
                        coroutineScope.launch { zoom3DInspector(-0.12) }
                    },
                    onZoomIn = {
                        coroutineScope.launch { zoom3DInspector(0.12) }
                    },
                    onReset = {
                        coroutineScope.launch { reset3DInspectorView() }
                    },
                    onExit = {
                        coroutineScope.launch { toggle3DInspector() }
                    },
                )
            }
        }

        if (isScriptRecording) {
            Box(
                modifier =
                    Modifier
                        .fillMaxSize()
                        .statusBarsPadding()
                        .padding(top = 12.dp, end = 12.dp),
                contentAlignment = Alignment.TopEnd,
            ) {
                RecordingStopButton(
                    onClick = { scriptPlaybackState.requestAbort() },
                )
            }
        }
    }

    LaunchedEffect(isIn3DInspector) {
        if (!isIn3DInspector) {
            inspectorMode = "rotate"
        }
    }

    LaunchedEffect(isScriptRecording) {
        if (isScriptRecording) {
            panels.closeAll()
            pendingWelcomeFromHelp = false
            forceShowWelcome = false
            showWelcome = false
        }
    }

    if (!isScriptRecording) {
        BrowserPanels(
            panels = panels,
            tabStore = tabStore,
            tabs = tabs,
            activeTabId = activeTabId,
            deviceInfo = deviceInfo,
            status = LocalControlStatus(isServerRunning, isMDNSAdvertising),
            pairingCoordinator = pairingCoordinator,
            pageTitle = pageTitle,
            currentUrl = currentUrl,
            onNavigate = ::navigate,
            onShowWelcome = { pendingWelcomeFromHelp = true },
        )
    }
    PanelRequests(handlerContext, panels)

    LaunchedEffect(panels.settings, pendingWelcomeFromHelp) {
        if (!panels.settings && pendingWelcomeFromHelp) {
            pendingWelcomeFromHelp = false
            forceShowWelcome = true
            showWelcome = true
        }
    }
}

private fun Context.isTabletDevice(): Boolean = resources.configuration.smallestScreenWidthDp >= 600
