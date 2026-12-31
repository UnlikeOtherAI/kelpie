import SwiftUI

/// Main browser window: toolbar + renderer view + floating menu overlay.
struct BrowserView: View {
    @ObservedObject var browserState: BrowserState
    @ObservedObject var serverState: ServerState
    @ObservedObject var rendererState: RendererState
    @ObservedObject var viewportState: ViewportState
    @ObservedObject var bookmarkStore = BookmarkStore.shared
    @ObservedObject var aiState = AIState.shared
    /// Each window owns its own tab list. The browser runtime does NOT
    /// inject a shared store — that was the source of the HTTP-routing bug
    /// where `tabId=X` in one window resolved against another window's tabs.
    @ObservedObject var tabStore: TabStore
    @State var isChromeCollapsed = false
    @State private var isWindowFullscreen = false
    @State var hoveredLinkURL = ""
    @State private var showSettings = false
    @State private var showBookmarks = false
    @StateObject var chromeAppearance = BrowserChromeAppearance()
    @State private var showNetworkInspector = false
    @State var isAIPanelOpen: Bool = KelpieStorage.defaults.bool(forKey: "com.kelpie.macos.ai-panel-open")
    @State var aiPanelTab: AIPanelTab = .models
    @State var aiPanelWidth: CGFloat = {
        let v = KelpieStorage.defaults.double(forKey: "com.kelpie.macos.ai-panel-width")
        return CGFloat(v >= 200 ? v : 250)
    }()
    @State var isIn3DInspector = false
    @State var inspectorMode = "rotate"
    @AppStorage("hideWelcomeCard", store: KelpieStorage.defaults) var hideWelcome = false
    @State private var showWelcome = false
    @State var welcomePresentationSource: WelcomeCardPresentationSource = .automatic
    @AppStorage("skipInsecureWarning", store: KelpieStorage.defaults) var skipInsecureWarning = false
    @State var pendingInsecureURL: URL?
    @State var addressFocusRequested = false
    /// Stable per-window id used by `WindowRegistry` so HTTP handlers can
    /// route `(windowId, tabId)` requests to the correct shell.
    let ownsWindowChrome: Bool
    let windowId: String

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                ConnectControls(compact: true)
                if !serverState.isScriptRecording {
                    Group {
                        if !ownsWindowChrome || isWindowFullscreen {
                            browserTabs.padding(.horizontal, 12)
                        } else {
                            Color.clear.frame(height: BrowserChromeLayout.tabStripHeight)
                        }
                    }
                        .background(BrowserChromeStyle.tabs)
                        .zIndex(2)
                    if !isChromeCollapsed {
                    // URL bar — above all overlays so buttons are always clickable
                    URLBarView(
                        appearance: chromeAppearance,
                        browserState: browserState,
                        progressTabID: tabStore.activeTabID,
                        activeTabEngine: tabStore.activeEngine,
                        rendererState: rendererState,
                        viewportState: viewportState,
                        aiState: aiState,
                        isAIPanelOpen: isAIPanelOpen,
                        onNavigate: navigate,
                        onBack: { serverState.handlerContext.goBack(windowId: windowId) },
                        onForward: { serverState.handlerContext.goForward(windowId: windowId) },
                        onReload: { isChromeCollapsed = false; serverState.handlerContext.reloadPage(windowId: windowId) },
                        onHome: showStartPage,
                        isStartPage: tabStore.activeTab?.isStartPage == true,
                        onAIToggle: handleAIPillTap,
                        onSnapshot3D: {
                            Task { @MainActor in
                                await toggle3DInspector()
                            }
                        },
                        is3DActive: isIn3DInspector,
                        inspectorMode: inspectorMode,
                        onSetInspectorMode: { mode in
                            Task { @MainActor in
                                await set3DInspectorMode(mode)
                            }
                        },
                        onInspectorZoomIn: {
                            Task { @MainActor in
                                await zoom3DInspector(by: 0.12)
                            }
                        },
                        onInspectorZoomOut: {
                            Task { @MainActor in
                                await zoom3DInspector(by: -0.12)
                            }
                        },
                        onInspectorReset: {
                            Task { @MainActor in
                                await reset3DInspectorView()
                            }
                        },
                        onSwitchRenderer: { engine in
                            Task {
                                guard engine != tabStore.activeEngine, !rendererState.isSwitching else { return }
                                if isIn3DInspector {
                                    await exit3DInspector()
                                }
                                guard !rendererState.isSwitching else { return }
                                if let activeTab = tabStore.activeTab {
                                    await serverState.switchTabEngine(activeTab, in: tabStore, to: engine)
                                } else {
                                    await serverState.switchRenderer(to: engine)
                                }
                            }
                        },
                        onBookmarks: { showBookmarks = true },
                        onAddBookmark: addCurrentBookmark,
                        onNetworkInspector: { showNetworkInspector = true },
                        onSettings: { showSettings = true },
                        addressFocusRequested: $addressFocusRequested
                    )
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .zIndex(2)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    }

                }

                HStack(spacing: 0) {
                    // Renderer with overlays
                    ZStack {
                        rendererSurface

                        if let message = serverState.shellToastMessage, !serverState.isScriptRecording {
                            VStack {
                                Spacer()
                                ShellToastCardView(message: message)
                                    .padding(.bottom, 20)
                                    .transition(.move(edge: .bottom).combined(with: .opacity))
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .allowsHitTesting(false)
                            .zIndex(20)
                        }

                        if serverState.isScriptRecording {
                            VStack {
                                HStack {
                                    Spacer()
                                    RecordingStopButton {
                                        serverState.requestScriptAbort()
                                    }
                                    .padding(.top, 12)
                                    .padding(.trailing, 12)
                                }
                                Spacer()
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .zIndex(30)
                        }
                    }
                    .overlay {
                        if !serverState.isScriptRecording {
                            BrowserLinkPreview(url: hoveredLinkURL)
                        }
                    }

                    // AI panel — outside the overlay ZStack so buttons are always clickable
                    if isAIPanelOpen && !serverState.isScriptRecording, let tab = tabStore.activeTab {
                        AppKitResizeHandle(panelWidth: $aiPanelWidth, onDragEnd: persistAIPanelWidth)
                        AIChatPanel(
                            aiState: aiState,
                            session: tab.chatSession,
                            selectedTab: $aiPanelTab,
                            onClose: { isAIPanelOpen = false }
                        )
                        .frame(width: aiPanelWidth)
                    }
                }
            }
            .clipped()

            if showWelcome && shouldShowWelcomeCard {
                WelcomeCardView {
                    withAnimation(.easeOut(duration: 0.18)) {
                        showWelcome = false
                        welcomePresentationSource = .automatic
                    }
                }
                .transition(.opacity)
                .zIndex(30)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: browserState.currentURL) { _, _ in
            isChromeCollapsed = false
            hoveredLinkURL = ""
        }
        .onChange(of: browserState.isLoading) { _, isLoading in
            guard isLoading else { return }
            isChromeCollapsed = false
            guard serverState.handlerContext.isIn3DInspector || isIn3DInspector else { return }
            serverState.handlerContext.mark3DInspectorInactive(notify: false)
            isIn3DInspector = false
            inspectorMode = "rotate"
        }
        .animation(.easeOut(duration: 0.2), value: serverState.shellToastMessage != nil)
        .background {
            if ownsWindowChrome {
            WindowChromeBridge(
                title: windowTitle,
                tabs: AnyView(browserTabs),
                showsTabs: !serverState.isScriptRecording && !isWindowFullscreen,
                onFullscreenChange: { isWindowFullscreen = $0 },
                minimumWindowSize: NSSize(
                    width: viewportState.minimumWindowSize.width + (isAIPanelOpen ? 206 : 0),
                    height: viewportState.minimumWindowSize.height
                )
            )
            .frame(width: 0, height: 0)
            }
        }
        .background(
            WindowRegistrationBridge(windowId: windowId, tabStore: tabStore, ownsWindowChrome: ownsWindowChrome)
                .frame(width: 0, height: 0)
        )
        .background(
            BrowserCommandBridge(
                actions: BrowserCommandActions(
                    hardReload: { isChromeCollapsed = false; serverState.handlerContext.hardReloadPage(windowId: windowId) },
                    newTab: { handleNewTabCommand() },
                    closeTab: { handleCloseTabCommand() },
                    addBookmark: addCurrentBookmark,
                    showSettings: { showSettings = true }
                )
            )
            .frame(width: 0, height: 0)
        )
        .sheet(isPresented: $showSettings) {
            SettingsView(serverState: serverState, rendererState: rendererState, tabStore: tabStore, onNavigate: navigate)
        }
        .onChange(of: isChromeCollapsed) { _, collapsed in chromeAppearance.setCollapsed(collapsed) }
        .pairingDialog(coordinator: serverState.pairingCoordinator)
        .sheet(isPresented: $showBookmarks) {
            BookmarksView(
                currentTitle: browserState.pageTitle,
                currentURL: browserState.currentURL,
                onNavigate: navigate
            )
        }
        .sheet(isPresented: $showNetworkInspector) {
            NetworkInspectorView()
        }
        .sheet(isPresented: Binding(
            get: { pendingInsecureURL != nil },
            set: { if !$0 { pendingInsecureURL = nil } }
        )) {
            if let url = pendingInsecureURL {
                InsecurePageWarningView(
                    url: url,
                    skipInFuture: $skipInsecureWarning,
                    onContinue: {
                        let targetURL = url
                        pendingInsecureURL = nil
                        serverState.handlerContext.load(url: targetURL, windowId: windowId)
                    },
                    onCancel: { pendingInsecureURL = nil }
                )
            }
        }
        .onAppear {
            if let activeTab = tabStore.activeTab {
                activateTab(activeTab)
            }
            // Register this window with the registry and install its
            // tab-mutation callbacks so HTTP handlers can route per-window
            // requests here.
            registerWindow()
            // Remove focus from URL bar on launch
            if ownsWindowChrome {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    NSApplication.shared.keyWindow?.makeFirstResponder(nil)
                }
            }
            Task { @MainActor in
                aiState.configure(router: serverState.router)
                aiState.onAuthFailureNavigate = { [weak serverState] url in
                    serverState?.handlerContext.load(url: url)
                }
            }
        }
        .onDisappear {
            WindowRegistry.shared.unregister(id: windowId)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            SessionStore.save(tabs: tabStore.tabs, activeID: tabStore.activeTabID)
            NetworkTrafficStore.shared.flush()
        }
        .onChange(of: rendererState.activeEngine) { _, _ in
            hoveredLinkURL = ""
            if chromeUnderlap == 0 { isChromeCollapsed = false }
            if let tab = tabStore.activeTab { connectNewTab(tab) }
        }
        .onChange(of: tabStore.activeTab?.engine) { _, _ in
            hoveredLinkURL = ""
            if chromeUnderlap == 0 { isChromeCollapsed = false }
            if let tab = tabStore.activeTab { connectNewTab(tab) }
        }
        .onChange(of: viewportState.resolutionLabel) { _, _ in
            if chromeUnderlap == 0 { isChromeCollapsed = false }
            notifyRendererViewportChangeIfNeeded()
        }
        .onChange(of: viewportState.showsViewportStageChrome) { _, _ in
            if chromeUnderlap == 0 { isChromeCollapsed = false }
            notifyRendererViewportChangeIfNeeded()
        }
        .onExitCommand {
            if showWelcome && shouldShowWelcomeCard {
                showWelcome = false
                welcomePresentationSource = .automatic
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .showWelcomeCard)) { notification in
            let source = WelcomeCardPresentationSource(
                rawValue: notification.object as? String ?? ""
            ) ?? .automatic
            withAnimation(.easeOut(duration: 0.18)) {
                welcomePresentationSource = source
                showWelcome = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .snapshot3DExited)) { _ in
            isIn3DInspector = false
            inspectorMode = "rotate"
        }
        .onChange(of: isAIPanelOpen) { _, open in
            KelpieStorage.defaults.set(open, forKey: "com.kelpie.macos.ai-panel-open")
        }
        .onChange(of: serverState.isScriptRecording) { _, isRecording in
            guard isRecording else { return }
            showSettings = false
            showBookmarks = false
            showNetworkInspector = false
            showWelcome = false
            pendingInsecureURL = nil
            isAIPanelOpen = false
        }
    }
}
