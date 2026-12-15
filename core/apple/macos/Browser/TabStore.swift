import Foundation
import AppKit
import Combine
import WebKit

/// Everything a caller can ask for when opening a tab beyond its URL.
///
/// `dataStore` is resolved by the caller (the `new-tab` handler or the session
/// restore) rather than looked up here, because resolution can fail — an
/// invalid partition string, or one that is mid-teardown — and those failures
/// have to reach the HTTP response, not a tab constructor.
struct TabSpec {
    var selectOnCreate = true
    var engine: RendererState.Engine?
    var name: String?
    var partition: String?
    var persistent = true
    var dataStore: WKWebsiteDataStore?
    /// A browsing context WebKit already created for a page's new window. Its
    /// configuration carries the opener's data store, so `dataStore` is unused.
    var pageRenderer: WKWebViewRenderer?
}

@MainActor
final class Tab: ObservableObject, Identifiable {
    let id = UUID()
    var renderer: WKWebViewRenderer
    let chatSession: AIChatSession
    #if !KELPIE_WEBKIT_ONLY
    var chromiumRenderer: CEFRenderer?
    #endif
    @Published var engine: RendererState.Engine

    /// Storage container this tab is bound to; `nil` means the shared default
    /// store. Immutable: a tab cannot change identity mid-life, and a partition
    /// only makes sense for the web view it was built with.
    let partition: String?
    /// `false` when the partition's storage is in-memory only. Always `true`
    /// for an unpartitioned tab, which uses the persistent default store.
    let persistent: Bool

    /// Free-form display label. Published because the tab bar shows it in place
    /// of the page title.
    @Published var name: String?
    @Published var title: String = "Start Page"
    @Published var currentURL: String = "" {
        didSet {
            if currentURL != oldValue { chatSession.allowActions = false }
        }
    }
    @Published var isLoading: Bool = false
    @Published var favicon: NSImage?
    @Published var isStartPage: Bool = true
    @Published var certificateWarning: CertificateWarning?

    /// Label shown in the tab bar: the caller-supplied name when there is one,
    /// otherwise the page title.
    var displayLabel: String {
        guard let name, !name.isEmpty else { return title }
        return name
    }

    private var lastHistoryURL: String = ""
    private var lastHistoryTitle: String = ""
    private var lastObservedHistoryClearGeneration = HistoryStore.shared.clearGeneration

    init(spec: TabSpec = TabSpec(), defaultEngine: RendererState.Engine = .webkit) {
        self.engine = spec.engine ?? defaultEngine
        self.name = spec.name
        self.partition = spec.partition
        self.persistent = spec.persistent
        self.renderer = spec.pageRenderer ?? WKWebViewRenderer(dataStore: spec.dataStore)
        // WebKit is about to load the page's request into a supplied context.
        self.isStartPage = spec.pageRenderer == nil
        self.chatSession = AIChatSession(tabId: id.uuidString)
        renderer.downloadTabId = id.uuidString
        renderer.partition = spec.partition
    }

    deinit {
        // Break WKUserContentController retain cycle before the renderer is released.
        // Tab is always created and destroyed on the main actor.
        MainActor.assumeIsolated {
            renderer.invalidate()
        }
    }

    func recordHistoryIfNeeded(url: String, title: String) {
        syncHistoryTrackingIfNeeded()
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, trimmedURL != lastHistoryURL else { return }

        lastHistoryURL = trimmedURL
        lastHistoryTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        HistoryStore.shared.record(url: trimmedURL, title: title)
    }

    func updateHistoryTitleIfNeeded(url: String, title: String) {
        syncHistoryTrackingIfNeeded()
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !trimmedTitle.isEmpty else { return }
        guard trimmedURL == lastHistoryURL, trimmedTitle != lastHistoryTitle else { return }

        lastHistoryTitle = trimmedTitle
        HistoryStore.shared.updateLatestTitle(for: trimmedURL, title: trimmedTitle)
    }

    private func syncHistoryTrackingIfNeeded() {
        let currentGeneration = HistoryStore.shared.clearGeneration
        guard currentGeneration != lastObservedHistoryClearGeneration else { return }
        lastObservedHistoryClearGeneration = currentGeneration
        lastHistoryURL = ""
        lastHistoryTitle = ""
    }
}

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
    var activeRenderer: (any RendererEngine)? { activeTab.flatMap(renderer(for:)) }
    var isActiveSurfaceVisible: Bool {
        guard let tab = activeTab, !tab.isStartPage else { return false }
        #if !KELPIE_WEBKIT_ONLY
        // A listing must not create a renderer just to check its visibility.
        if tab.engine == .chromium { return tab.chromiumRenderer?.isSurfaceVisible == true }
        #endif
        return tab.renderer.isSurfaceVisible
    }

    // Keyed by tab ID so unbind() can cancel cleanly.
    private var tabSinks: [UUID: AnyCancellable] = [:]
    private var popups: [UUID: [UUID: WKPopupWindow]] = [:]
    private var sessionPersistence = true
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
            activeTabID = restoredTabs[min(activeIndex, restoredTabs.count - 1)].id
            return
        }

        let initial = Tab(defaultEngine: engine)
        bind(initial)
        tabs = [initial]
        activeTabID = initial.id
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
        bind(tab)
        if tab.engine == .webkit { tab.renderer.load(url: url) }
        return tab
    }

    @discardableResult
    func addTab(spec: TabSpec = TabSpec()) -> Tab {
        if spec.selectOnCreate {
            NessieConnection.shared.personChangedTab()
            activeRenderer?.willDeactivate()
        }
        let tab = Tab(spec: spec, defaultEngine: engine)
        bind(tab)
        tabs.append(tab)
        if spec.selectOnCreate { activeTabID = tab.id }
        persistSession()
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
                activeTabID = tabs[min(idx, tabs.count - 1)].id
            }
        }
        if let id = closing.partition { partitionsRegistry.releaseIfUnused(id: id) }
        persistSession()
    }

    func selectTab(id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        if id != activeTabID {
            NessieConnection.shared.personChangedTab()
            activeRenderer?.willDeactivate()
        }
        activeTabID = id
        persistSession()
    }

    /// Everything a tab derives from its renderer's navigation state: title,
    /// URL, loading, history and the start page screenshot. The renderer has a
    /// single state callback, so whoever installs it (this store, or a window
    /// adopting the tab) must route through here.
    func rendererStateChanged(_ tab: Tab, from renderer: any RendererEngine) {
        guard renderer.engineName == tab.engine.rawValue else { return }
        if tab.engine == .chromium, tab.isStartPage { return }
        let rawTitle = renderer.currentTitle
        let warning = renderer.certificateWarning
        let nextURL = warning?.url ?? renderer.currentURL?.absoluteString ?? ""
        tab.certificateWarning = warning
        tab.title = warning != nil ? "Not Secure" : (rawTitle.isEmpty ? "Start Page" : rawTitle)
        tab.currentURL = nextURL
        tab.isLoading = renderer.isLoading
        if sessionPersistence, warning == nil {
            tab.recordHistoryIfNeeded(url: nextURL, title: rawTitle)
            tab.updateHistoryTitleIfNeeded(url: nextURL, title: rawTitle)
        }
        capturePreviewIfSettled(tab)
    }

    private func bind(_ tab: Tab) {
        tab.renderer.onOpenWindow = { [weak self, weak tab] configuration, features in
            guard let self, let tab, tab.engine == .webkit else { return nil }
            switch WebKitWindowPolicy.placement(for: features) {
            case .popup:
                if tab !== self.activeTab {
                    return self.openPageTab(from: tab, configuration: configuration, select: false)
                }
                return self.openPopup(for: tab, configuration: configuration, features: features)
            case .tab:
                guard let host = self.tabHost else { return self.openPageTab(from: tab, configuration: configuration, select: tab === self.activeTab) }
                let webView = host.openPageTab(from: tab, configuration: configuration, select: true)
                WindowRegistry.shared.entry(hosting: host)?.window?.makeKeyAndOrderFront(nil)
                return webView
            }
        }
        tab.renderer.onStateChange = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.rendererStateChanged(tab, from: tab.renderer)
        }
        tabSinks[tab.id] = tab.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.persistSession()
            }
    }

    /// Hosts a page's new-window context as a selected tab in this store's
    /// window, through the same path as a tab the person opens. WebKit loads
    /// the request into the returned view and keeps the opener relationship it
    /// chose (none for `noopener`).
    private func openPageTab(from opener: Tab, configuration: WKWebViewConfiguration, select: Bool) -> WKWebView? {
        guard !isClosed, opener.engine == .webkit else { return nil }
        let renderer = WKWebViewRenderer(configuration: configuration)
        let spec = TabSpec(selectOnCreate: select, engine: .webkit, partition: opener.partition, persistent: opener.persistent, pageRenderer: renderer)
        let callbacks = WindowRegistry.shared.entry(hosting: self)?.callbacks
        let tab = callbacks?.onNewTab(spec) ?? addTab(spec: spec)
        let tabID = tab.id
        renderer.onClose = { [weak self] in
            guard let self else { return }
            if let callbacks { callbacks.onCloseTab(tabID) } else { self.closeTab(id: tabID) }
        }
        return renderer.webView
    }

    /// Chromium cannot hand its new-window context to a tab, so a clicked
    /// new-window link is replayed as a selected tab for its URL.
    private func openChromiumTab(_ url: URL, from opener: Tab) {
        guard !isClosed, opener.engine == .chromium else { return }
        let spec = TabSpec(selectOnCreate: opener === activeTab, engine: .chromium, partition: opener.partition, persistent: opener.persistent)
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

    /// Start page screenshots come from the person's own session only, never
    /// from an isolated renderer harness.
    private func capturePreviewIfSettled(_ tab: Tab) {
        guard sessionPersistence, tab.engine == .webkit else { return }
        SitePreviewCapturer.shared.tabChanged(tab) { [weak self, weak tab] in
            guard let self, let tab else { return false }
            return self.activeTabID == tab.id
        }
    }

    private func unbind(_ tab: Tab) {
        SitePreviewCapturer.shared.tabClosed(tab.id)
        tab.chatSession.close()
        tab.renderer.onStateChange = nil
        tab.renderer.onOpenWindow = nil
        tab.renderer.onClose = nil
        tab.renderer.invalidate()
        closePopups(for: tab.id)
        #if !KELPIE_WEBKIT_ONLY
        tab.chromiumRenderer?.retire()
        tab.chromiumRenderer = nil
        #endif
        tabSinks.removeValue(forKey: tab.id)
    }

    private func closePopups(for openerID: UUID) {
        guard let children = popups.removeValue(forKey: openerID) else { return }
        for popup in children.values { popup.close() }
    }

    func closeAll() {
        guard !isClosed else { return }
        isClosed = true
        persistSession()
        sessionPersistence = false
        let partitions = Set(tabs.compactMap(\.partition))
        for tab in tabs {
            unbind(tab)
        }
        tabs = []
        activeTabID = nil
        for id in partitions { partitionsRegistry.releaseIfUnused(id: id) }
    }

    private func persistSession() {
        guard sessionPersistence else { return }
        SessionStore.save(tabs: tabs, activeID: activeTabID)
    }

    #if !KELPIE_WEBKIT_ONLY
    private func chromiumHostContainer() -> NSView? {
        if let container = rendererContainer, container.window != nil { return container }
        if let host = activeTab?.chromiumRenderer?.containerView.superview, host.window != nil { return host }
        if let host = activeTab?.renderer.makeView().superview, host.window != nil { return host }
        return rendererContainer ?? activeTab?.chromiumRenderer?.containerView.superview ?? activeTab?.renderer.makeView().superview
    }
    #endif

    func renderer(for tab: Tab) -> (any RendererEngine)? {
        if tab.engine == .webkit { return tab.renderer }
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
        if !tab.isStartPage, let url = URL(string: tab.currentURL), !tab.currentURL.isEmpty {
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

    /// Switches one tab's engine without touching other tabs in the window.
    func setEngine(_ targetEngine: RendererState.Engine, for tab: Tab) {
        guard tab.engine != targetEngine else { return }
        if tab === activeTab { activeRenderer?.willDeactivate() }
        closePopups(for: tab.id)
        tab.engine = targetEngine
        syncTabURLAfterEngineChange(tab)
        persistSession()
    }

    /// Switches the store's default engine and every open tab. A Chromium tab
    /// which has never been shown stays lazy until its surface is selected.
    func selectEngine(_ engine: RendererState.Engine) {
        let changingDefault = engine != self.engine
        let tabsToChange = tabs.filter { $0.engine != engine }
        guard changingDefault || !tabsToChange.isEmpty else { return }
        activeRenderer?.willDeactivate()
        self.engine = engine
        for tab in tabsToChange {
            closePopups(for: tab.id)
            tab.engine = engine
            syncTabURLAfterEngineChange(tab)
        }
        persistSession()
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
