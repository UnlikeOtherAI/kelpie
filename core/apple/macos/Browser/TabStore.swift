import Foundation
import AppKit
import Combine
import WebKit

@MainActor
final class TabStore: ObservableObject {
    @Published private(set) var tabs: [Tab] = []
    @Published private(set) var activeTabID: UUID?
    /// Default engine for new tabs that do not specify an explicit `engine`.
    private(set) var engine: RendererState.Engine = .webkit
    private(set) var isClosed = false
    /// Live AppKit view hosting this window's renderers, used to attach background
    /// Chromium tabs even while the active tab is WebKit or showing the Start Page.
    weak var rendererContainer: NSView?

    var activeTab: Tab? { tabs.first { $0.id == activeTabID } }
    var activeEngine: RendererState.Engine { activeTab?.engine ?? engine }
    var activeRenderer: (any RendererEngine)? {
        guard let tab = activeTab else { return nil }
        if tab.isStartPage && !tab.hasLiveRenderer { return nil }
        return renderer(for: tab)
    }
    var isActiveSurfaceVisible: Bool {
        guard let tab = activeTab, !tab.isStartPage else { return false }
        #if !KELPIE_WEBKIT_ONLY
        // A listing must not create a renderer just to check its visibility.
        if tab.engine == .chromium { return tab.chromiumRenderer?.isSurfaceVisible == true }
        #endif
        return tab.webkitRenderer?.isSurfaceVisible == true
    }

    // Keyed by tab ID so unbind() can cancel cleanly.
    private var tabSinks: [UUID: [AnyCancellable]] = [:]
    var popups: [UUID: [UUID: WKPopupWindow]] = [:]
    private var sessionPersistence = true
    private var pendingPersistTask: Task<Void, Never>?
    var memoryMaintenanceTimer: Timer?
    var memoryPressureSource: DispatchSourceMemoryPressure?
    var appHideObserver: NSObjectProtocol?
    var windowMiniaturizeObserver: NSObjectProtocol?
    var agentActivityAssertion: NSObjectProtocol?
    var mediaProbeTabIDs: Set<UUID> = []
    private let partitionsRegistry = PartitionRegistry.shared
    /// The browser store that receives tabs this store's pages open. A pop-up's
    /// isolated store hands them to its root browser window, so closing the
    /// pop-up does not close them.
    private weak var tabHost: TabStore?

    init(engine: RendererState.Engine = .webkit) {
        self.engine = engine
        var restoredTabs: [Tab] = []
        var activeIndex = 0
        // Index against the tabs that actually came back, not against the
        // persisted records: a dropped partitioned tab would otherwise shift
        // the selection onto the wrong tab.
        for record in SessionStore.load() {
            guard let tab = restore(record) else { continue }
            if record.isActive { activeIndex = restoredTabs.count }
            restoredTabs.append(tab)
        }
        if !restoredTabs.isEmpty {
            tabs = restoredTabs
            let selected = restoredTabs[min(activeIndex, restoredTabs.count - 1)]
            activeTabID = selected.id
            // Materialize and load ONLY the active restored tab at launch;
            // inactive tabs stay dormant until selected or targeted.
            if selected.engine == .webkit, let url = URL(string: selected.currentURL), !selected.currentURL.isEmpty {
                selected.renderer.load(url: url)
            }
            startMemoryManagement()
            return
        }

        let initial = Tab(defaultEngine: engine)
        bind(initial)
        tabs = [initial]
        activeTabID = initial.id
        startMemoryManagement()
    }

    /// An isolated renderer harness owns in-memory tabs without touching the
    /// person's browser session or history.
    init(isolatedTab: Tab, tabHost: TabStore? = nil) {
        self.engine = isolatedTab.engine
        sessionPersistence = false
        self.tabHost = tabHost
        bind(isolatedTab)
        tabs = [isolatedTab]
        activeTabID = isolatedTab.id
    }

    deinit {
        MainActor.assumeIsolated {
            stopMemoryManagement()
        }
    }

    /// Rebuild one tab from its persisted record, or `nil` when it must not be
    /// restored: a non-persistent partition (its storage is gone), or a
    /// partition the registry no longer knows about (restoring it under a fresh
    /// store would fork the identity behind a familiar name).
    private func restore(_ record: SessionStore.TabRecord) -> Tab? {
        guard let url = URL(string: record.url) else { return nil }
        let savedEngine = record.engine.flatMap(RendererState.Engine.init(rawValue:))
        let tabEngine = savedEngine.flatMap { RendererState.Engine.allCases.contains($0) ? $0 : nil } ?? engine
        var spec = TabSpec(engine: tabEngine, name: record.name)
        if let partition = record.partition {
            guard record.persistent else {
                print("[TabStore] dropping non-persistent restored tab for partition \"\(partition)\"")
                return nil
            }
            if tabEngine == .webkit {
                guard let resolved = PartitionRegistry.shared.rebind(id: partition) else {
                    print("[TabStore] dropping restored tab for unavailable partition \"\(partition)\"")
                    return nil
                }
                spec.partition = resolved.id
                spec.persistent = resolved.persistent
                spec.dataStore = resolved.dataStore
            } else {
                #if !KELPIE_WEBKIT_ONLY
                guard PartitionRegistry.shared.hasChromiumPartition(id: partition) else {
                    print("[TabStore] dropping restored Chromium tab for unavailable partition \"\(partition)\"")
                    return nil
                }
                spec.partition = partition
                spec.persistent = true
                #else
                return nil
                #endif
            }
        }
        let tab = Tab(spec: spec, defaultEngine: tabEngine)
        tab.isStartPage = false
        tab.currentURL = url.absoluteString
        tab.title = url.host ?? url.absoluteString
        bind(tab)
        return tab
    }

    @discardableResult
    func addTab(spec: TabSpec = TabSpec()) -> Tab {
        if spec.selectOnCreate {
            NessieConnection.shared.personChangedTab()
            activeTab?.lastActiveAt = Date()
            activeTab?.backgroundMemoryPurged = false
            activeRenderer?.willDeactivate()
        }
        let tab = Tab(spec: spec, defaultEngine: engine)
        bind(tab)
        tabs.append(tab)
        if spec.selectOnCreate { activeTabID = tab.id }
        persistSessionNow()
        return tab
    }

    func closeTab(id: UUID) {
        if id == activeTabID { NessieConnection.shared.personChangedTab() }
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }

        let closing = tabs[idx]
        unbind(closing)
        if tabs.count == 1 {
            let replacement = Tab(defaultEngine: engine)
            bind(replacement)
            tabs = [replacement]
            activeTabID = replacement.id
        } else {
            tabs.remove(at: idx)
            if activeTabID == id {
                let next = tabs[min(idx, tabs.count - 1)]
                next.lastActiveAt = Date()
                next.backgroundMemoryPurged = false
                activeTabID = next.id
            }
        }
        if let partition = closing.partition { partitionsRegistry.releaseIfUnused(id: partition) }
        syncAgentBackgroundHosting()
        persistSessionNow()
    }

    func selectTab(id: UUID) {
        guard let target = tabs.first(where: { $0.id == id }) else { return }
        if id != activeTabID {
            NessieConnection.shared.personChangedTab()
            activeTab?.lastActiveAt = Date()
            activeTab?.backgroundMemoryPurged = false
            activeRenderer?.willDeactivate()
        }
        target.lastActiveAt = Date()
        target.backgroundMemoryPurged = false
        activeTabID = id
        syncAgentBackgroundHosting()
        persistSessionNow()
    }

    /// Everything a tab derives from its renderer's navigation state: title,
    /// URL, loading, history and the start page screenshot.
    func rendererStateChanged(_ tab: Tab, from renderer: any RendererEngine) {
        guard renderer.engineName == tab.engine.rawValue else { return }
        if tab.engine == .chromium, tab.isStartPage { return }
        let rawTitle = renderer.currentTitle
        let warning = renderer.certificateWarning
        let liveURL = warning?.url ?? renderer.currentURL?.absoluteString ?? ""
        let loadError = (renderer as? WKWebViewRenderer)?.lastNavigationError
            ?? chromiumNavigationError(for: renderer)
        if tab.isRestoringFromDormancy {
            let restored = warning != nil || loadError != nil ||
                (!renderer.isLoading && !liveURL.isEmpty && liveURL != "about:blank")
            if restored { tab.isRestoringFromDormancy = false }
        }
        let preservingRestored = tab.isRestoringFromDormancy && (liveURL.isEmpty || liveURL == "about:blank")
        tab.certificateWarning = warning
        if !preservingRestored {
            tab.title = warning != nil ? "Not Secure" : (rawTitle.isEmpty ? "Start Page" : rawTitle)
            tab.currentURL = liveURL
        }
        tab.isLoading = renderer.isLoading || preservingRestored
        if sessionPersistence, warning == nil, !preservingRestored {
            tab.recordHistoryIfNeeded(url: liveURL, title: rawTitle)
            tab.updateHistoryTitleIfNeeded(url: liveURL, title: rawTitle)
        }
        capturePreviewIfSettled(tab)
    }

    private func bindWebKitRenderer(_ wkRenderer: WKWebViewRenderer, to tab: Tab) {
        wkRenderer.onOpenWindow = { [weak self, weak tab] configuration, features in
            guard let self, let tab, tab.engine == .webkit else { return nil }
            switch WebKitWindowPolicy.placement(for: features) {
            case .popup:
                if tab !== self.activeTab {
                    return self.openPageTab(from: tab, configuration: configuration, select: false)
                }
                return self.openPopup(for: tab, configuration: configuration, features: features)
            case .tab:
                guard let host = self.tabHost else {
                    return self.openPageTab(from: tab, configuration: configuration, select: tab === self.activeTab)
                }
                let webView = host.openPageTab(from: tab, configuration: configuration, select: true)
                WindowRegistry.shared.entry(hosting: host)?.window?.makeKeyAndOrderFront(nil)
                return webView
            }
        }
        wkRenderer.onStateChange = { [weak self, weak tab, weak wkRenderer] in
            guard let self, let tab, let wkRenderer else { return }
            self.rendererStateChanged(tab, from: wkRenderer)
        }
    }

    private func bind(_ tab: Tab) {
        tab.onWebKitRendererCreated = { [weak self, weak tab] wkRenderer in
            guard let self, let tab else { return }
            self.bindWebKitRenderer(wkRenderer, to: tab)
        }
        if let existing = tab.webkitRenderer {
            bindWebKitRenderer(existing, to: tab)
        }
        let uiSink = tab.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        let persistSink = Publishers.Merge4(
            tab.$currentURL.removeDuplicates().map { _ in () },
            tab.$engine.removeDuplicates().map { _ in () },
            tab.$name.removeDuplicates().map { _ in () },
            tab.$isStartPage.removeDuplicates().map { _ in () }
        )
        .dropFirst(4)
        .sink { [weak self] _ in
            self?.schedulePersistSession()
        }
        tabSinks[tab.id] = [uiSink, persistSink]
    }

    private func openPageTab(from opener: Tab, configuration: WKWebViewConfiguration, select: Bool) -> WKWebView? {
        guard !isClosed, opener.engine == .webkit else { return nil }
        let renderer = WKWebViewRenderer(configuration: configuration)
        let spec = TabSpec(
            selectOnCreate: select,
            engine: .webkit,
            partition: opener.partition,
            persistent: opener.persistent,
            pageRenderer: renderer
        )
        let callbacks = WindowRegistry.shared.entry(hosting: self)?.callbacks
        let tab = callbacks?.onNewTab(spec) ?? addTab(spec: spec)
        if hasActiveAgentLease(opener) {
            markAgentActivity(for: tab)
        }
        let tabID = tab.id
        renderer.onClose = { [weak self] in
            guard let self else { return }
            if let callbacks { callbacks.onCloseTab(tabID) } else { self.closeTab(id: tabID) }
        }
        return renderer.webView
    }

    private func openChromiumTab(_ url: URL, from opener: Tab) {
        guard !isClosed, opener.engine == .chromium else { return }
        let spec = TabSpec(
            selectOnCreate: opener === activeTab,
            engine: .chromium,
            partition: opener.partition,
            persistent: opener.persistent
        )
        let tab = WindowRegistry.shared.entry(hosting: self)?.callbacks?.onNewTab(spec) ?? addTab(spec: spec)
        tab.isStartPage = false
        let target = renderer(for: tab)
        tab.currentURL = url.absoluteString
        target?.load(url: url)
    }

    private func openPopup(for opener: Tab, configuration: WKWebViewConfiguration, features: WKWindowFeatures) -> WKWebView {
        let popup = WKPopupWindow(opener: opener, configuration: configuration, features: features, tabHost: tabHost ?? self)
        let openerID = opener.id
        let popupID = popup.id
        popups[openerID, default: [:]][popupID] = popup
        popup.onClose = { [weak self] in
            self?.popups[openerID]?.removeValue(forKey: popupID)
        }
        popup.show()
        return popup.webView
    }

    private func capturePreviewIfSettled(_ tab: Tab) {
        guard sessionPersistence, tab.engine == .webkit else { return }
        SitePreviewCapturer.shared.tabChanged(tab) { [weak self, weak tab] in
            guard let self, let tab else { return false }
            return self.activeTabID == tab.id
        }
    }

    private func unbind(_ tab: Tab) {
        SitePreviewCapturer.shared.tabClosed(tab.id)
        if tab.hasChatSession { tab.chatSession.close() }
        tab.onWebKitRendererCreated = nil
        // Keep the invalidated renderer reference on the closing tab object so
        // callers holding a handle during teardown observe the invalidated view
        // without lazily constructing a new WKWebView; TabStore drops `tab` right after.
        tab.retireWebKitRenderer(keepReference: true)
        closePopups(for: tab.id)
        tab.retireChromiumRenderer()
        tabSinks.removeValue(forKey: tab.id)
    }

    private func closePopups(for openerID: UUID) {
        guard let children = popups.removeValue(forKey: openerID) else { return }
        for popup in children.values { popup.close() }
    }

    func closeAll() {
        guard !isClosed else { return }
        isClosed = true
        stopMemoryManagement()
        persistSessionNow()
        sessionPersistence = false
        let partitions = Set(tabs.compactMap(\.partition))
        for tab in tabs {
            unbind(tab)
        }
        tabs = []
        activeTabID = nil
        for id in partitions { partitionsRegistry.releaseIfUnused(id: id) }
    }

    private func schedulePersistSession() {
        guard sessionPersistence else { return }
        pendingPersistTask?.cancel()
        pendingPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self?.persistSessionNow()
        }
    }

    private func persistSessionNow() {
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        guard sessionPersistence else { return }
        SessionStore.save(tabs: tabs, activeID: activeTabID)
    }

    #if !KELPIE_WEBKIT_ONLY
    private func chromiumHostContainer() -> NSView? {
        if let container = rendererContainer, container.window != nil { return container }
        if let host = activeTab?.chromiumRenderer?.containerView.superview, host.window != nil { return host }
        if let host = activeTab?.webkitRenderer?.makeView().superview, host.window != nil { return host }
        return rendererContainer ?? activeTab?.chromiumRenderer?.containerView.superview ?? activeTab?.webkitRenderer?.makeView().superview
    }
    #endif

    func renderer(for tab: Tab, restoreIfDormant: Bool = true) -> (any RendererEngine)? {
        if tab.engine == .webkit {
            let wasDormant = tab.webkitRenderer == nil
            let wkRenderer = tab.renderer
            let activeLease = hasActiveAgentLease(tab)
            wkRenderer.keepHTTPNavigationsInBrowser = activeLease
            wkRenderer.applyAgentActivityPolicy(
                backgroundHosted: wkRenderer.isBackgroundHosted,
                agentLeased: activeLease
            )
            if wasDormant, restoreIfDormant, !tab.isStartPage, !tab.currentURL.isEmpty,
               let url = URL(string: tab.currentURL),
               wkRenderer.currentURL == nil, wkRenderer.pendingNavigationURL == nil {
                tab.isRestoringFromDormancy = true
                wkRenderer.load(url: url)
            }
            return wkRenderer
        }
        #if !KELPIE_WEBKIT_ONLY
        if let chromium = tab.chromiumRenderer {
            if tab !== activeTab, chromium.containerView.superview == nil, let host = chromiumHostContainer() {
                chromium.attachInBackground(to: host)
            }
            return chromium
        }
        let chromium = CEFRenderer(tabID: tab.id, partition: tab.partition)
        tab.chromiumRenderer = chromium
        if tab !== activeTab, let host = chromiumHostContainer() {
            chromium.attachInBackground(to: host)
        }
        chromium.onStateChange = { [weak self, weak tab, weak chromium] in
            guard let self, let tab, let chromium else { return }
            self.rendererStateChanged(tab, from: chromium)
        }
        chromium.onOpenTab = { [weak self, weak tab] url in
            guard let self, let tab else { return }
            self.openChromiumTab(url, from: tab)
        }
        if restoreIfDormant, !tab.isStartPage, let url = URL(string: tab.currentURL), !tab.currentURL.isEmpty {
            tab.isRestoringFromDormancy = true
            chromium.load(url: url)
        }
        return chromium
        #else
        return nil
        #endif
    }

    /// Updates the default engine for new tabs in this store without altering existing tabs.
    func setDefaultEngine(_ engine: RendererState.Engine) {
        self.engine = engine
    }

    /// Switches one tab's engine without touching other tabs in the window,
    /// releasing the outgoing engine immediately so dual renderers never coexist.
    func setEngine(_ targetEngine: RendererState.Engine, for tab: Tab) {
        guard tab.engine != targetEngine else { return }
        if tab === activeTab { activeRenderer?.willDeactivate() }
        closePopups(for: tab.id)
        if targetEngine == .chromium {
            tab.retireWebKitRenderer()
        } else {
            tab.retireChromiumRenderer()
        }
        tab.engine = targetEngine
        syncTabURLAfterEngineChange(tab)
        syncAgentBackgroundHosting()
        persistSessionNow()
    }

    /// Switches the store's default engine and every open tab. Incoming tabs
    /// stay lazy until shown or targeted; outgoing renderers are released at once.
    func selectEngine(_ engine: RendererState.Engine) {
        let changingDefault = engine != self.engine
        let tabsToChange = tabs.filter { $0.engine != engine }
        guard changingDefault || !tabsToChange.isEmpty else { return }
        activeRenderer?.willDeactivate()
        self.engine = engine
        for tab in tabsToChange {
            closePopups(for: tab.id)
            if engine == .chromium {
                tab.retireWebKitRenderer()
            } else {
                tab.retireChromiumRenderer()
            }
            tab.engine = engine
            if tab === activeTab {
                syncTabURLAfterEngineChange(tab)
            }
        }
        syncAgentBackgroundHosting()
        persistSessionNow()
    }

    private func syncTabURLAfterEngineChange(_ tab: Tab) {
        guard !tab.isStartPage, !tab.currentURL.isEmpty, let url = URL(string: tab.currentURL) else { return }
        let target: (any RendererEngine)?
        #if !KELPIE_WEBKIT_ONLY
        target = tab.engine == .webkit ? tab.renderer : tab.chromiumRenderer
        #else
        target = tab.renderer
        #endif
        if let target, target.currentURL != url { target.load(url: url) }
    }
}
