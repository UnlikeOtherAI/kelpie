import Foundation
import AppKit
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
    var isPopup = false
    var openerTabID: UUID?
    /// Start as a live page (`isStartPage == false`) even when `pageRenderer` is nil.
    var startAsPage = false
}

@MainActor
final class Tab: ObservableObject, Identifiable {
    let id = UUID()
    let compatibility = TabCompatibility()
    /// Lazily realized WebKit renderer. Nil for Chromium tabs, unvisited Start
    /// Page tabs, dormant restored tabs, and hibernated background tabs.
    private(set) var webkitRenderer: WKWebViewRenderer?
    private var webkitDataStore: WKWebsiteDataStore?
    /// Installed by `TabStore` so lazy WebKit materialization binds delegates automatically.
    var onWebKitRendererCreated: ((WKWebViewRenderer) -> Void)?

    /// Materializes the WebKit renderer on demand for callers that require a
    /// live `WKWebViewRenderer` (tests, direct WebKit flows, active WebKit tabs).
    var renderer: WKWebViewRenderer {
        if let existing = webkitRenderer { return existing }
        let created = WKWebViewRenderer(dataStore: webkitDataStore)
        compatibility.restore(on: created.webView)
        created.downloadTabId = id.uuidString
        created.partition = partition
        webkitRenderer = created
        onWebKitRendererCreated?(created)
        return created
    }

    private var chatSessionStorage: AIChatSession?
    var hasChatSession: Bool { chatSessionStorage != nil }
    var chatSession: AIChatSession {
        if let existing = chatSessionStorage { return existing }
        let session = AIChatSession(tabId: id.uuidString)
        chatSessionStorage = session
        return session
    }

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
    /// `true` when this tab hosts a website-opened pop-up window.
    let isPopup: Bool
    /// The tab that opened this pop-up window, if any.
    let openerTabID: UUID?

    /// Free-form display label. Published because the tab bar shows it in place
    /// of the page title.
    @Published var name: String?
    @Published var title: String = "Start Page"
    @Published var currentURL: String = "" {
        didSet {
            if currentURL != oldValue { chatSessionStorage?.allowActions = false }
        }
    }
    @Published var isLoading: Bool = false
    @Published var favicon: NSImage?
    @Published var isStartPage: Bool = true
    @Published var certificateWarning: CertificateWarning?
    var lastActiveAt = Date()
    var lastAgentActivityAt: Date?
    var isRestoringFromDormancy = false
    var backgroundMemoryPurged = false

    func markAgentActivity(at now: Date = Date()) {
        lastActiveAt = now
        lastAgentActivityAt = now
        backgroundMemoryPurged = false
    }

    /// Label shown in the tab bar: the caller-supplied name when there is one,
    /// otherwise the page title.
    var displayLabel: String {
        guard let name, !name.isEmpty else { return title }
        return name
    }

    var hasLiveRenderer: Bool {
        if webkitRenderer != nil { return true }
        #if !KELPIE_WEBKIT_ONLY
        if chromiumRenderer != nil { return true }
        #endif
        return false
    }

    private var lastHistoryURL: String = ""
    private var lastHistoryTitle: String = ""
    private var lastObservedHistoryClearGeneration = HistoryStore.shared.clearGeneration

    init(spec: TabSpec = TabSpec(), defaultEngine: RendererState.Engine = .webkit) {
        self.engine = spec.engine ?? defaultEngine
        self.name = spec.name
        self.partition = spec.partition
        self.persistent = spec.persistent
        self.isPopup = spec.isPopup
        self.openerTabID = spec.openerTabID
        self.webkitDataStore = spec.dataStore
        self.webkitRenderer = spec.pageRenderer
        // WebKit is about to load the page's request into a supplied context, or
        // the caller created a pop-up page directly (such as a Chromium pop-up).
        self.isStartPage = !spec.startAsPage && spec.pageRenderer == nil
        if let existing = webkitRenderer {
            existing.downloadTabId = id.uuidString
            existing.partition = spec.partition
        }
    }

    deinit {
        // Break WKUserContentController retain cycle before the renderer is released.
        // Tab is always created and destroyed on the main actor.
        MainActor.assumeIsolated {
            webkitRenderer?.invalidate()
        }
    }

    func replaceWebKitRenderer(with dataStore: WKWebsiteDataStore) {
        webkitDataStore = dataStore
        guard let current = webkitRenderer else { return }
        guard current.websiteDataStore !== dataStore else { return }
        let oldOpenWindow = current.onOpenWindow
        let oldStateChange = current.onStateChange
        let oldClose = current.onClose
        current.onOpenWindow = nil
        current.onStateChange = nil
        current.onClose = nil
        current.invalidate()
        let replacement = WKWebViewRenderer(dataStore: dataStore)
        compatibility.restore(on: replacement.webView)
        replacement.downloadTabId = id.uuidString
        replacement.partition = partition
        replacement.onOpenWindow = oldOpenWindow
        replacement.onStateChange = oldStateChange
        replacement.onClose = oldClose
        webkitRenderer = replacement
    }

    func retireWebKitRenderer(keepReference: Bool = false) {
        guard let current = webkitRenderer else { return }
        current.onStateChange = nil
        current.onOpenWindow = nil
        current.onClose = nil
        current.invalidate()
        if !keepReference {
            webkitRenderer = nil
        }
    }

    func retireChromiumRenderer() {
        #if !KELPIE_WEBKIT_ONLY
        chromiumRenderer?.retire()
        chromiumRenderer = nil
        #endif
    }

    /// Discards live engine backing stores while keeping tab identity and URL so
    /// selecting or automating the tab later restores it transparently.
    func discardRenderers() {
        retireWebKitRenderer()
        retireChromiumRenderer()
        isLoading = false
        isRestoringFromDormancy = false
        backgroundMemoryPurged = false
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
