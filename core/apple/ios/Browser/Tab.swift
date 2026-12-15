import Foundation
import WebKit

/// A single browser tab. Owns a WKWebView and observes its state via KVO.
@MainActor
final class BrowserTab: ObservableObject, Identifiable {
    let id = UUID()
    let webView: WKWebView
    let partition: String?
    let name: String?
    private let recordsHistory: Bool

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

    /// A bounded thumbnail captured only while this tab is on screen.
    func capturePreview() {
        guard webView.window != nil, webView.bounds.width > 0, !isStartPage else { return }
        let request = UUID()
        previewRequest = request
        let url = webView.url
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = 260
        configuration.rect = CGRect(origin: .zero, size: CGSize(
            width: webView.bounds.width, height: min(webView.bounds.height, webView.bounds.width / Self.tallestPreview)
        ))
        webView.takeSnapshot(with: configuration) { [weak self] image, _ in
            guard let self, self.previewRequest == request, self.webView.url == url else { return }
            self.preview = image
        }
    }

    private var observations: [NSKeyValueObservation] = []
    private var lastHistoryURL: String = ""
    private var lastHistoryTitle: String = ""
    private var lastObservedHistoryClearGeneration: Int

    init(webView: WKWebView, isStartPage: Bool = true, recordsHistory: Bool = true, partition: String? = nil, name: String? = nil) {
        self.partition = partition
        self.name = name
        self.webView = webView
        self.isStartPage = isStartPage
        self.recordsHistory = recordsHistory
        lastObservedHistoryClearGeneration = recordsHistory ? HistoryStore.shared.clearGeneration : 0
        setupObservations()
    }

    private func setupObservations() {
        observations.append(webView.observe(\.url) { [weak self] wv, _ in
            Task { @MainActor in
                // A failed provisional restore can reset WKWebView.url to nil.
                // Keep the saved destination so an offline restart cannot erase the tab.
                guard let self, let nextURL = wv.url?.absoluteString else { return }
                if self.currentURL != nextURL { self.preview = nil; self.previewRequest = UUID() }
                self.currentURL = nextURL
                // Every route to a document ends the start page: the address bar,
                // a favourite, history, a link and the control API alike.
                if Self.endsStartPage(nextURL) { self.isStartPage = false }
                self.recordHistoryIfNeeded(url: nextURL)
            }
        })
        observations.append(webView.observe(\.title) { [weak self] wv, _ in
            Task { @MainActor in
                guard let self else { return }
                let nextTitle = wv.title ?? ""
                self.pageTitle = nextTitle
                self.updateHistoryTitleIfNeeded(title: nextTitle)
            }
        })
        observations.append(webView.observe(\.isLoading) { [weak self] wv, _ in
            Task { @MainActor in self?.isLoading = wv.isLoading }
        })
        observations.append(webView.observe(\.estimatedProgress) { [weak self] wv, _ in
            Task { @MainActor in self?.progress = wv.estimatedProgress }
        })
        observations.append(webView.observe(\.canGoBack) { [weak self] wv, _ in
            Task { @MainActor in self?.canGoBack = wv.canGoBack }
        })
        observations.append(webView.observe(\.canGoForward) { [weak self] wv, _ in
            Task { @MainActor in self?.canGoForward = wv.canGoForward }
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

    /// Break WKUserContentController retain cycles before deallocation.
    func invalidate() {
        previewRequest = UUID()
        preview = nil
        webView.uiDelegate = nil
        observations.removeAll()
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "kelpieNetwork")
        ucc.removeScriptMessageHandler(forName: "kelpieConsole")
        ucc.removeScriptMessageHandler(forName: "kelpie3DSnapshot")
    }
}
