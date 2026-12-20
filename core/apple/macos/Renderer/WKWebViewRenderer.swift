import AppKit
import WebKit

private struct WKRendererTimeoutError: LocalizedError, Sendable {
    let operation: String

    var errorDescription: String? {
        "\(operation) timed out"
    }
}

private struct WKRendererNilResultError: LocalizedError, Sendable {
    let operation: String

    var errorDescription: String? {
        "\(operation) returned no result"
    }
}

private final class WKRendererCompletion<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false
    private let continuation: CheckedContinuation<T, Error>

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, Error>) {
        lock.lock()
        guard !didResume else {
            lock.unlock()
            return
        }
        didResume = true
        lock.unlock()
        continuation.resume(with: result)
    }
}

/// WKWebView-based renderer conforming to RendererEngine (Safari/WebKit).
@MainActor
final class WKWebViewRenderer: NSObject, RendererEngine, WKScriptMessageHandler, WKNavigationDelegate {
    let engineName = "webkit"
    nonisolated private static let operationTimeoutSeconds: TimeInterval = 8

    let webView: WKWebView
    private var observations: [NSKeyValueObservation] = []
    private var documentNavigationStart: Date?
    private var capturedDocumentResponseURL: String?

    // MARK: - Navigation state (published via onStateChange)
    private(set) var currentURL: URL?
    private(set) var currentTitle: String = ""
    private(set) var isLoading: Bool = false
    private(set) var canGoBack: Bool = false
    private(set) var canGoForward: Bool = false
    private(set) var estimatedProgress: Double = 0.0
    var certificateWarning: CertificateWarning?
    var partition: String?
    var pendingNavigationURL: URL?

    /// Most recent main-frame load failure, cleared at the start of each new
    /// provisional navigation. Read by `NavigationHandler` to surface
    /// NAVIGATION_ERROR for DNS failures / connection-refused / interrupted
    /// loads instead of a false success or TIMEOUT. Lives on the renderer (not
    /// HandlerContext) because macOS has one WKWebView per tab and the
    /// navigation delegate is the renderer itself.
    private(set) var lastNavigationError: String?

    /// Per-renderer JavaScript dialog store. macOS genuinely supports multiple
    /// windows/tabs, each with its own WKWebView; a process-wide singleton would
    /// let a dialog in one window dismiss a pending dialog in another. The
    /// WKUIDelegate panels below enqueue into THIS instance, and handlers reach
    /// it via `HandlerContext.dialogState(windowId:tabId:)`.
    let dialogState = DialogState()

    var onStateChange: (() -> Void)?
    var onScriptMessage: ((_ name: String, _ body: [String: Any]) -> Void)?
    /// Hosts a browsing context the page opened (a tab or a pop-up window).
    var onOpenWindow: ((WKWebViewConfiguration, WKWindowFeatures) -> WKWebView?)?
    /// The page called `window.close()` on a context it opened.
    var onClose: (() -> Void)?
    /// The owning tab, reported on downloads this page starts.
    var downloadTabId: String?
    var downloadStore: DownloadStore = .shared

    /// - Parameter dataStore: the partition's website data store, or `nil` for
    ///   the shared default store. Supplied by the caller rather than resolved
    ///   here so partition failures surface in the HTTP response instead of
    ///   inside a renderer constructor. Every cookie/storage path already reads
    ///   `webView.configuration.websiteDataStore`, so it follows automatically.
    convenience init(dataStore: WKWebsiteDataStore? = nil) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore ?? KelpieWebsiteData.store
        // Sign-in widgets can relay a click from an embedded frame before
        // opening the window. That callback has no WebKit user gesture.
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        self.init(configuration: config)
    }

    init(configuration: WKWebViewConfiguration) {
        configuration.applicationNameForUserAgent = BrowserUserAgent.webKitApplicationName
        // A popup configuration inherits the opener's controller. Give each
        // renderer its own handlers so closing it cannot unregister the opener's.
        let ucc = WKUserContentController()
        configuration.userContentController = ucc
        // Inject network bridge FIRST (saves postMessage ref before console bridge masks messageHandlers)
        ucc.addUserScript(Self.networkBridgeScript)
        ucc.addUserScript(Self.webSocketBridgeScript)
        ucc.addUserScript(Self.consoleBridgeScript)

        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)

        super.init()

        ucc.add(self, name: "kelpieNetwork")
        ucc.add(self, name: "kelpieConsole")
        ucc.add(self, name: "kelpie3DSnapshot")

        webView.navigationDelegate = self
        webView.uiDelegate = self
        ExternalAppPrompt.trackUserInput()
        webView.allowsBackForwardNavigationGestures = true
        webView.customUserAgent = BrowserUserAgent.activeOverride

        setupObservations()
    }

    // MARK: - RendererEngine

    func makeView() -> NSView { webView }

    /// Breaks the retain cycle between the renderer and WKUserContentController
    /// and releases KVO observers, delegates, and view-hierarchy ownership.
    /// Must be called before the owning Tab is released or hibernated.
    func invalidate() {
        // Stop active loads and release KVO observers first.
        webView.stopLoading()
        observations.forEach { $0.invalidate() }
        observations.removeAll()
        // Stop receiving new panels before dismissing the one WebKit is waiting on.
        webView.uiDelegate = nil
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
        certificateWarning = nil
        dialogState.cancelCurrent()
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: "kelpieNetwork")
        ucc.removeScriptMessageHandler(forName: "kelpieConsole")
        ucc.removeScriptMessageHandler(forName: "kelpie3DSnapshot")
        BrowserDiagnostics.clear(forTarget: self)
    }

    func load(url: URL) {
        lastNavigationError = nil
        certificateWarning = nil
        pendingNavigationURL = url
        onStateChange?()
        ConnectDocument.issued(self, navigation: webView.load(URLRequest(url: url)))
    }

    /// Clears any captured navigation error. Used by `NavigationHandler` to start
    /// a navigation from a clean slate before driving `load(url:)`.
    func clearNavigationError() {
        lastNavigationError = nil
    }

    func goBack() {
        certificateWarning = nil
        ConnectDocument.issued(self, navigation: webView.goBack())
    }
    func goForward() {
        certificateWarning = nil
        ConnectDocument.issued(self, navigation: webView.goForward())
    }
    func reload() {
        if let urlString = certificateWarning?.url, let url = URL(string: urlString) {
            load(url: url)
            return
        }
        certificateWarning = nil
        ConnectDocument.issued(self, navigation: webView.reload())
    }
    func hardReload() {
        certificateWarning = nil
        webView.reloadFromOrigin()
    }

    func evaluateJS(_ script: String) async throws -> Any? {
        try await withWebKitTimeout("JavaScript evaluation") { completion in
            webView.evaluateJavaScript(script) { result, error in
                if let error {
                    completion(.failure(error))
                } else {
                    completion(.success(result))
                }
            }
        }
    }

    func evaluatePageJS(_ script: String) async throws -> Any? {
        try await PageJavaScript.evaluate(script, in: webView)
    }

    func evaluateBrowserControlJS(_ script: String) async throws -> Any? {
        // The gateway bounds its response while retaining the real renderer lease.
        try await BrowserControlWebKit.evaluate(script, in: webView)
    }

    /// The tab's cookie store: the default store, or its partition's store.
    var websiteDataStore: WKWebsiteDataStore { webView.configuration.websiteDataStore }

    func takeSnapshot() async throws -> NSImage {
        let config = WKSnapshotConfiguration()
        let snapshotBounds = webView.bounds
        let topInset: CGFloat
        if #available(macOS 26.0, *) { topInset = webView.obscuredContentInsets.top } else { topInset = 0 }
        // WebKit snapshots start at the layout viewport origin, already excluding
        // obscured chrome. Subtract only its height; offsetting y would crop page content.
        config.rect = CGRect(
            origin: .zero,
            size: CGSize(
                width: snapshotBounds.width.rounded(),
                height: max(1, snapshotBounds.height - topInset).rounded()
            )
        )
        return try await withWebKitTimeout("Snapshot capture") { completion in
            webView.takeSnapshot(with: config) { image, error in
                if let error {
                    completion(.failure(error))
                } else if let image {
                    completion(.success(image))
                } else {
                    completion(.failure(WKRendererNilResultError(operation: "Snapshot capture")))
                }
            }
        }
    }

    private func withWebKitTimeout<T>(
        _ operation: String,
        _ start: (@escaping (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let completion = WKRendererCompletion(continuation)
            start { result in
                completion.resume(with: result)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.operationTimeoutSeconds) {
                completion.resume(with: .failure(WKRendererTimeoutError(operation: operation)))
            }
        }
    }

    // MARK: - KVO

    private func setupObservations() {
        observations = [
            webView.observe(\.estimatedProgress) { [weak self] wv, _ in
                Task { @MainActor in
                    self?.estimatedProgress = wv.estimatedProgress
                    self?.onStateChange?()
                }
            },
            webView.observe(\.title) { [weak self] wv, _ in
                Task { @MainActor in
                    self?.currentTitle = wv.title ?? ""
                    self?.onStateChange?()
                }
            },
            webView.observe(\.url) { [weak self] wv, _ in
                Task { @MainActor in
                    self?.currentURL = wv.url
                    self?.onStateChange?()
                }
            },
            webView.observe(\.isLoading) { [weak self] wv, _ in
                Task { @MainActor in
                    self?.isLoading = wv.isLoading
                    self?.onStateChange?()
                }
            },
            webView.observe(\.canGoBack) { [weak self] wv, _ in
                Task { @MainActor in
                    self?.canGoBack = wv.canGoBack
                    self?.onStateChange?()
                }
            },
            webView.observe(\.canGoForward) { [weak self] wv, _ in
                Task { @MainActor in
                    self?.canGoForward = wv.canGoForward
                    self?.onStateChange?()
                }
            }
        ]
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(_ uc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        let diagnostics = BrowserDiagnostics.forTarget(self)
        if message.name == "kelpieConsole" { diagnostics.recordConsole(body) }
        if message.name == "kelpieNetwork" { diagnostics.recordNetwork(body) }
        onScriptMessage?(message.name, body)
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        guard type == .microphone else {
            decisionHandler(.prompt)
            return
        }
        guard frame.isMainFrame, webView.window?.isKeyWindow == true,
              let site = MacMicrophonePermission.origin(scheme: origin.protocol, host: origin.host, port: origin.port)
        else { decisionHandler(.deny); return }

        let navigationStart = documentNavigationStart
        MacMicrophonePermission.request(
            site,
            stillCurrent: { [weak self, weak webView] in
                guard let self, let webView, webView.window?.isVisible == true, !webView.isHiddenOrHasHiddenAncestor,
                      self.documentNavigationStart == navigationStart else { return false }
                return MacMicrophonePermission.origin(for: webView.url) == site
            },
            completion: { decisionHandler($0 ? .grant : .deny) }
        )
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        self.isLoading = false
        self.onStateChange?()
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        ConnectDocument.navigated(self, navigation: navigation)
        // Each new provisional navigation starts clean — clear any error captured
        // by a superseded load so a cancelled-then-successful sequence is not fatal.
        NotificationCenter.default.post(name: .kelpieBrowserDocumentChanged, object: downloadTabId)
        self.lastNavigationError = nil
        self.certificateWarning = nil
        self.documentNavigationStart = Date()
        self.capturedDocumentResponseURL = nil
        BrowserDiagnostics.forTarget(self).documentResponse = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.recordNavigationFailure(error)
        self.isLoading = false
        self.onStateChange?()
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        self.recordNavigationFailure(error)
        self.isLoading = false
        self.onStateChange?()
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        self.recordMainDocumentResponse(navigationResponse)
        let disposition = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")
        let download = DownloadPolicy.shouldDownload(
            canShowMIMEType: navigationResponse.canShowMIMEType,
            contentDisposition: disposition
        )
        decisionHandler(download ? .download : .allow)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        switch WebKitWindowPolicy.externalAppDecision(for: navigationAction, in: webView) {
        case .load:
            if navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url {
                pendingNavigationURL = url
            }
            // `<a download>` asks for a file before any response arrives.
            decisionHandler(navigationAction.shouldPerformDownload ? .download : .allow)
        case .drop:
            decisionHandler(.cancel)
        case .ask(let request):
            decisionHandler(.cancel)
            ExternalAppPrompt.present(request, from: webView)
        }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        ExternalAppAllowance.of(webView).documentCommitted()
    }

    // The navigation is cancelled and the tab keeps its current document.
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        downloadStore.track(download, tabId: downloadTabId, origin: .page)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        downloadStore.track(download, tabId: downloadTabId, origin: .page)
    }

    /// Fetches `url` as a file through this tab's own website data store, so
    /// the request carries the tab's cookies and sign-ins. `track` runs inside
    /// WebKit's callback so the delegate is in place before any response.
    func startDownload<T>(url: URL, track: @escaping (WKDownload) -> T) async -> T {
        await withCheckedContinuation { continuation in
            webView.startDownload(using: URLRequest(url: url)) { download in
                continuation.resume(returning: track(download))
            }
        }
    }

    func markCertificateWarning(_ warning: CertificateWarning) {
        certificateWarning = warning
        lastNavigationError = nil
        isLoading = false
        onStateChange?()
    }

    /// Captures a real main-frame load failure, ignoring benign cancellations
    /// that do not represent a navigation error: `NSURLErrorCancelled` (-999)
    /// is fired for a superseded load (e.g. a redirect, an http→https upgrade,
    /// or a programmatic stopLoading), not an actual failure to load.
    /// WebKit's frame-load-interrupted (102) is the policy change that turns a
    /// navigation into a download; the tab stays on its document.
    private func recordNavigationFailure(_ error: Error) {
        if certificateWarning != nil { return }
        let ns = error as NSError
        if ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain", ns.code == Self.frameLoadInterruptedByPolicyChange { return }
        self.lastNavigationError = NavigationFailure.message(for: ns)
    }

    nonisolated static let frameLoadInterruptedByPolicyChange = 102

    // MARK: - Bridge Scripts (same JS as iOS)

    // These are the same bridge scripts from iOS ConsoleHandler.bridgeScript
    // and NetworkBridge.bridgeScript, copied here because they reference
    // WKUserScript which is specific to this renderer.
    static let consoleBridgeScript: WKUserScript = ConsoleHandler.bridgeScript
    static let networkBridgeScript: WKUserScript = NetworkBridge.bridgeScript
    static let webSocketBridgeScript: WKUserScript = WebSocketBridge.bridgeScript

    private func recordMainDocumentResponse(_ navigationResponse: WKNavigationResponse) {
        guard navigationResponse.isForMainFrame,
              let response = navigationResponse.response as? HTTPURLResponse,
              let url = response.url?.absoluteString,
              capturedDocumentResponseURL != url else {
            return
        }

        let contentType = response.mimeType
            ?? response.value(forHTTPHeaderField: "Content-Type")
            ?? "text/html"
        let size = Int(response.expectedContentLength)
        let responseHeaders = response.allHeaderFields.reduce(into: [String: String]()) { headers, item in
            headers[String(describing: item.key)] = String(describing: item.value)
        }

        NetworkTrafficStore.shared.appendDocumentNavigation(
            url: url,
            statusCode: response.statusCode,
            contentType: contentType,
            responseHeaders: responseHeaders,
            size: size > 0 ? size : 0,
            startedAt: documentNavigationStart ?? Date()
        )

        BrowserDiagnostics.forTarget(self).documentResponse = (url, response.statusCode, contentType)
        capturedDocumentResponseURL = url
    }
}
