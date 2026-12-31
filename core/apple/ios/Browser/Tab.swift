import Foundation
import UIKit
import WebKit

/// A single browser tab. Lazily owns a WKWebView and observes its state via KVO
/// so dormant restored tabs and hibernated background tabs consume near-zero RAM.
@MainActor
final class BrowserTab: ObservableObject, Identifiable {
    let id = UUID()
    let compatibility = TabCompatibility()
    let websiteDataStore: WKWebsiteDataStore
    let partition: String?
    let name: String?
    private let recordsHistory: Bool
    private let webViewFactory: (() -> WKWebView)?

    private(set) var liveWebView: WKWebView?
    var hasLiveWebView: Bool { liveWebView != nil }
    var lastActiveAt = Date()
    var lastAgentActivityAt: Date?
    var isRestoringFromDormancy = false
    private(set) var savedInteractionState: Data?
    private var pendingRestoreURL: URL?

    func markAgentActivity(at now: Date = Date()) {
        lastActiveAt = now
        lastAgentActivityAt = now
    }

    private static let maxInteractionStateBytes = 512 * 1024

    /// Returns the live WKWebView, materializing and restoring state lazily if dormant.
    var webView: WKWebView {
        materializeWebView()
    }

    @Published var currentURL: String = ""
    @Published var pageTitle: String = ""
    @Published var isLoading: Bool = false
    @Published var progress: Double = 0.0
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isStartPage: Bool
    @Published var certificateWarning: CertificateWarning?
    var pendingNavigationURL: URL?
    @Published private(set) var preview: UIImage?
    private var previewRequest = UUID()

    func discardPreview() {
        previewRequest = UUID()
        preview = nil
    }

    @discardableResult
    func proceedPastCertificateWarning() -> URL? {
        guard let warning = certificateWarning, let url = URL(string: warning.url) else { return nil }
        CertificateTrustStore.shared.allow(
            partition: partition,
            host: warning.host,
            port: warning.port,
            fingerprint: warning.fingerprint
        )
        certificateWarning = nil
        pendingNavigationURL = url
        isStartPage = false
        webView.load(URLRequest(url: url))
        return url
    }

    func cancelCertificateWarning() {
        certificateWarning = nil
    }

    /// Whether a loaded address replaces the start page. A blank document does not.
    nonisolated static func endsStartPage(_ url: String) -> Bool {
        !url.isEmpty && url != "about:blank"
    }

    /// Width over height of the tallest preview, and of the tallest card that shows one.
    static let tallestPreview: CGFloat = 0.7

    /// A bounded thumbnail captured only while this tab is live and on screen.
    /// Captures at ~260 backing pixels wide (~9x smaller than 3x Retina points).
    func capturePreview() {
        guard let wv = liveWebView, wv.window != nil, wv.bounds.width > 0, !isStartPage else { return }
        let request = UUID()
        previewRequest = request
        let url = wv.url
        let displayScale = max(wv.window?.screen.scale ?? UIScreen.main.scale, 1.0)
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = NSNumber(value: Double(260.0 / displayScale))
        configuration.rect = CGRect(origin: .zero, size: CGSize(
            width: wv.bounds.width, height: min(wv.bounds.height, wv.bounds.width / Self.tallestPreview)
        ))
        wv.takeSnapshot(with: configuration) { [weak self] image, _ in
            guard let self, self.previewRequest == request, self.liveWebView === wv, wv.url == url else { return }
            self.preview = image
        }
    }

    private var observations: [NSKeyValueObservation] = []
    private var lastHistoryURL: String = ""
    private var lastHistoryTitle: String = ""
    private var lastObservedHistoryClearGeneration: Int

    /// Eager initializer used when a WKWebView already exists (popups, new-window tabs, unit tests).
    init(webView: WKWebView, isStartPage: Bool = true, recordsHistory: Bool = true, partition: String? = nil, name: String? = nil) {
        self.websiteDataStore = webView.configuration.websiteDataStore
        self.partition = partition
        self.name = name
        self.liveWebView = webView
        self.webViewFactory = nil
        self.isStartPage = isStartPage
        self.recordsHistory = recordsHistory
        lastObservedHistoryClearGeneration = recordsHistory ? HistoryStore.shared.clearGeneration : 0
        setupObservations(on: webView)
    }

    /// Lazy initializer for start-page tabs and dormant restored session tabs.
    init(
        dataStore: WKWebsiteDataStore,
        isStartPage: Bool = true,
        recordsHistory: Bool = true,
        partition: String? = nil,
        name: String? = nil,
        initialURL: String = "",
        webViewFactory: @escaping () -> WKWebView
    ) {
        self.websiteDataStore = dataStore
        self.partition = partition
        self.name = name
        self.liveWebView = nil
        self.webViewFactory = webViewFactory
        self.isStartPage = isStartPage
        self.recordsHistory = recordsHistory
        self.currentURL = initialURL
        self.pendingRestoreURL = initialURL.isEmpty ? nil : URL(string: initialURL)
        lastObservedHistoryClearGeneration = recordsHistory ? HistoryStore.shared.clearGeneration : 0
    }

    @discardableResult
    func materializeWebView() -> WKWebView {
        if let existing = liveWebView { return existing }
        guard let factory = webViewFactory else {
            fatalError("BrowserTab has neither a live WKWebView nor a factory")
        }
        let wv = factory()
        compatibility.restore(on: wv)
        liveWebView = wv
        setupObservations(on: wv)

        if let state = savedInteractionState {
            savedInteractionState = nil
            pendingRestoreURL = nil
            isRestoringFromDormancy = true
            isLoading = true
            wv.interactionState = state
        } else if let url = pendingRestoreURL {
            pendingRestoreURL = nil
            isRestoringFromDormancy = true
            isLoading = true
            wv.load(URLRequest(url: url))
        }
        return wv
    }

    /// Hide and suspend non-playing media when a tab moves into the background.
    func suspendForBackground() {
        guard let wv = liveWebView else { return }
        wv.isHidden = true
        wv.requestMediaPlaybackState { [weak wv] state in
            guard let wv, wv.isHidden, state != .playing else { return }
            wv.setAllMediaPlaybackSuspended(true)
            wv.closeAllMediaPresentations()
        }
    }

    /// Restore visibility and media playback when a tab becomes active.
    func resumeForForeground() {
        guard let wv = liveWebView else { return }
        wv.isHidden = false
        wv.setAllMediaPlaybackSuspended(false)
    }

    /// Reclaim the tab's WebContent process while preserving its URL and bounded interactionState.
    func discardWebView(preserveState: Bool = true) {
        guard let wv = liveWebView else { return }
        if preserveState, !isStartPage {
            if let url = wv.url?.absoluteString, Self.endsStartPage(url) {
                currentURL = url
            }
            pendingRestoreURL = URL(string: currentURL)
            if let state = wv.interactionState as? Data, state.count <= Self.maxInteractionStateBytes {
                savedInteractionState = state
            } else {
                savedInteractionState = nil
            }
        }
        previewRequest = UUID()
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        wv.stopLoading()
        wv.isHidden = true
        wv.setAllMediaPlaybackSuspended(true)
        wv.closeAllMediaPresentations()
        wv.navigationDelegate = nil
        wv.uiDelegate = nil
        wv.removeFromSuperview()
        let ucc = wv.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "kelpieNetwork")
        ucc.removeScriptMessageHandler(forName: "kelpieConsole")
        ucc.removeScriptMessageHandler(forName: "kelpie3DSnapshot")
        ucc.removeAllUserScripts()
        BrowserDiagnostics.clear(forTarget: wv)
        liveWebView = nil
        isLoading = false
        isRestoringFromDormancy = false
        progress = 0.0
    }

    private func setupObservations(on wv: WKWebView) {
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        observations.append(wv.observe(\.url) { [weak self] view, _ in
            Task { @MainActor in
                // A failed provisional restore can reset WKWebView.url to nil.
                // Keep the saved destination so an offline restart cannot erase the tab.
                guard let self, self.liveWebView === view, let nextURL = view.url?.absoluteString else { return }
                if self.isRestoringFromDormancy && !Self.endsStartPage(nextURL) { return }
                if self.currentURL != nextURL { self.preview = nil; self.previewRequest = UUID() }
                self.currentURL = nextURL
                if Self.endsStartPage(nextURL) { self.isStartPage = false }
                if self.isRestoringFromDormancy && !view.isLoading && Self.endsStartPage(nextURL) {
                    self.isRestoringFromDormancy = false
                }
                self.recordHistoryIfNeeded(url: nextURL)
            }
        })
        observations.append(wv.observe(\.title) { [weak self] view, _ in
            Task { @MainActor in
                guard let self, self.liveWebView === view else { return }
                let nextTitle = view.title ?? ""
                self.pageTitle = nextTitle
                self.updateHistoryTitleIfNeeded(title: nextTitle)
            }
        })
        observations.append(wv.observe(\.isLoading) { [weak self] view, _ in
            Task { @MainActor in
                guard let self, self.liveWebView === view else { return }
                self.isLoading = view.isLoading
                if self.isRestoringFromDormancy && !view.isLoading,
                   let live = view.url?.absoluteString, Self.endsStartPage(live) {
                    self.isRestoringFromDormancy = false
                }
            }
        })
        observations.append(wv.observe(\.estimatedProgress) { [weak self] view, _ in
            Task { @MainActor in
                guard let self, self.liveWebView === view else { return }
                self.progress = view.estimatedProgress
            }
        })
        observations.append(wv.observe(\.canGoBack) { [weak self] view, _ in
            Task { @MainActor in
                guard let self, self.liveWebView === view else { return }
                self.canGoBack = view.canGoBack
            }
        })
        observations.append(wv.observe(\.canGoForward) { [weak self] view, _ in
            Task { @MainActor in
                guard let self, self.liveWebView === view else { return }
                self.canGoForward = view.canGoForward
            }
        })
    }

    private func recordHistoryIfNeeded(url: String) {
        guard recordsHistory else { return }
        syncHistoryTrackingIfNeeded()
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, trimmedURL != lastHistoryURL else { return }

        lastHistoryURL = trimmedURL
        lastHistoryTitle = pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        HistoryStore.shared.record(url: trimmedURL, title: pageTitle)
    }

    private func updateHistoryTitleIfNeeded(title: String) {
        guard recordsHistory else { return }
        syncHistoryTrackingIfNeeded()
        let trimmedURL = currentURL.trimmingCharacters(in: .whitespacesAndNewlines)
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

    /// Break WKUserContentController retain cycles and release all state before deallocation.
    func invalidate() {
        previewRequest = UUID()
        preview = nil
        savedInteractionState = nil
        pendingRestoreURL = nil
        discardWebView(preserveState: false)
    }
}
